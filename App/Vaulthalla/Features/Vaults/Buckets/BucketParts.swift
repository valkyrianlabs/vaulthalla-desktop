import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

extension BucketState {
    var tone: StatusTone {
        switch self {
        case .filling, .removing: .info
        case .active: .ok
        case .paused: .warn
        case .other: .unknown
        }
    }
}

extension NodeQueries {
    /// A bucket was added, changed, removed or synced: the vault, its lists and its figures are stale.
    func refreshBuckets() {
        for prefix in ["vault.remote", "storage.vault", "stats.system.storage", "stats.vault"] { invalidate(prefix: prefix) }
    }
}

extension SettingAvailability {
    /// Whether this account may change where a vault is kept: editing it and rotating encryption keys, as the node asks
    /// for. The vault's own sync permission and the credential's are the node's to check. Nil: not known yet.
    static func buckets(_ actor: AccessActor?) -> SettingAvailability {
        guard let actor, !actor.canEditVaults || !actor.has("admin.keys.encryption.rotate") else { return .available }
        return .unavailable("Your role can see this vault's buckets but not change them. That takes the right to edit the vault and to rotate encryption keys.")
    }
}

/// How a bucket command that needs an approval didn't go through.
enum BucketFailure {
    case needsApprovalKey
    case cancelled
    case refused(WsError)
    case failed(String)
}

extension AppModel {
    /// Runs one of the bucket commands that need an approval, with this Mac's approval key for the node (one Touch ID,
    /// Apple Watch or password prompt). `run` gets the commands with the key, or without one on a Mac that has none:
    /// the node then says so and nothing starts.
    func bucketCommand<Answer: Sendable>(
        on node: Node, vaultID: Int64,
        _ run: (BucketCommands, (any ApprovalSigner)?, ApprovalContext?) async -> BucketCommands.Outcome<Answer>
    ) async -> Result<Answer, BucketFailureError> {
        guard let transport = transport(for: node.id) else { return .failure(.init(.refused(.disconnected))) }
        let signer = try? approvals?.signer(for: node.id)
        let outcome = await run(BucketCommands(transport, vaultID: vaultID), signer, ApprovalKeys.context(for: node))
        switch outcome {
        case .done(let answer): return .success(answer)
        case .needsApprovalKey: return .failure(.init(.needsApprovalKey))
        case .cancelled: return .failure(.init(.cancelled))
        case .refused(let error): return .failure(.init(.refused(error)))
        case .failed(let words): return .failure(.init(.failed(words)))
        }
    }
}

struct BucketFailureError: Error {
    var failure: BucketFailure
    init(_ failure: BucketFailure) { self.failure = failure }
}

/// A failure under a bucket form: what it means and what to do, or the server's own sentence for a code without words.
struct BucketFailureView: View {
    var failure: BucketFailure?
    var vaultID: Int64
    var node: Node
    /// Opens the place in Vault Settings where it can be put right.
    var onOpen: (BucketRefusal.Place) -> Void

    var body: some View {
        switch failure {
        case nil: EmptyView()
        case .cancelled:
            Callout(tone: .info, systemImage: "touchid") { Text("Not approved, so nothing was changed.") }
        case .failed(let words):
            Callout(tone: .danger, systemImage: "exclamationmark.circle") { Text(words) }
        case .needsApprovalKey:
            Callout(tone: .warn, systemImage: "touchid") {
                Text("This Mac can't approve it yet").fontWeight(.semibold)
                Text("\(node.displayName) asks for an approval here, and nothing was changed. Set up approvals on this Mac, or do this in the web console.")
                    .foregroundStyle(.fgMuted)
                ApprovalKeySetupOffer(node: node)
                    .padding(.top, 4)
            }
        case .refused(let error):
            if let refusal = BucketRefusal(error, vaultID: vaultID) {
                BucketRefusalView(refusal: refusal, serverWords: error.message, onOpen: onOpen)
            } else {
                MutationError(error: error)
            }
        }
    }
}

struct BucketRefusalView: View {
    var refusal: BucketRefusal
    var serverWords: String?
    var onOpen: (BucketRefusal.Place) -> Void

    var body: some View {
        Callout(tone: .warn, systemImage: "exclamationmark.triangle") {
            Text(refusal.text)
                .textSelection(.enabled)
            if refusal.keepsServerWords, let serverWords, !serverWords.isEmpty {
                Text(serverWords)
                    .font(.caption)
                    .foregroundStyle(.fgSubtle)
                    .textSelection(.enabled)
            }
            if let command = refusal.command {
                CommandSnippet(command: command)
                    .padding(.top, 4)
            }
            if let place = refusal.place {
                Button(place.action) { onOpen(place) }
                    .buttonStyle(.link)
            }
        }
    }
}

/// Paths a report names, and how many more there are.
struct BucketPaths: View {
    var paths: [String]
    var more: Int64

    var body: some View {
        if !paths.isEmpty {
            MirrorPathList(items: paths.map { .init(id: $0, path: $0, detail: "") },
                           more: more > 0 ? "and \(more.formatted()) more" : nil)
                .padding(.top, 4)
        }
    }
}

/// A sheet's body that scrolls once it is taller than fits on a small display, so its buttons stay in reach.
struct BucketSheetScroll<Content: View>: View {
    var maxHeight: CGFloat = 480
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: maxHeight)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// What a price reads like: "about $1.45", or that it isn't known. Never a made-up amount.
enum BucketPrice {
    static func text(_ amount: Decimal?, _ currency: String?) -> String {
        guard let amount, let currency, let money = CostFormat.money("\(amount)", currency) else { return "cost unknown" }
        return "about \(money)"
    }
}
