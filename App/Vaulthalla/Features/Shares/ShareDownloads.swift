import SwiftUI
import VHContract
import VHCore
import VHNodes

extension WsModel.ShareTransfer {
    var tone: StatusTone {
        switch state {
        case State.running: .info
        case State.complete: .ok
        case State.interrupted: .warn
        default: .unknown
        }
    }
}

/// The downloads of one link: who, how far, and why one stopped (`share.transfer.list`).
struct ShareDownloadsList: View {
    var shareID: String
    var queries: NodeQueries

    @State private var showsAll = false
    private static let few = 4

    var body: some View {
        let list = queries.query(Ws.Share.Transfer.List.self, .init(shareID: shareID))
        let transfers = list.value?.transfers ?? []
        let isRunning = transfers.contains { $0.state == WsModel.ShareTransfer.State.running }
        VStack(alignment: .leading, spacing: 12) {
            switch list.state {
            case .idle, .loading:
                ProgressView().controlSize(.small)
            case .failed(let error):
                InlineProblem(error: error, subject: "this link’s downloads")
            case .loaded:
                if transfers.isEmpty {
                    Text("Nobody has downloaded it yet.")
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                }
                ForEach(showsAll ? transfers : Array(transfers.prefix(Self.few)), id: \.id) { ShareDownloadRow(transfer: $0) }
                if transfers.count > Self.few {
                    Button(showsAll ? "Show Fewer" : "Show All \(transfers.count.formatted())") { showsAll.toggle() }
                        .buttonStyle(.link)
                        .font(.secondaryText)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .observing(list)
        .task(id: isRunning) {
            while isRunning, (try? await Task.sleep(for: .seconds(2))) != nil { await list.refresh() }
        }
    }
}

private struct ShareDownloadRow: View {
    var transfer: WsModel.ShareTransfer

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                StatusSymbol(tone: transfer.tone)
                Text(ShareTransferText.who(transfer))
                    .foregroundStyle(.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Text(ShareTransferText.label(transfer.state))
                    .foregroundStyle(transfer.tone.color)
            }
            .font(.bodyText)
            if transfer.state != WsModel.ShareTransfer.State.complete {
                ProgressView(value: Double(ShareTransferText.percent(transfer)), total: 100)
                    .controlSize(.small)
                    .tint(transfer.tone.color)
                    .accessibilityLabel("Sent")
            }
            Group {
                Text(ShareTransferText.progress(transfer))
                    .monospacedDigit()
                if let reason = ShareTransferText.reason(transfer) { Text(reason) }
            }
            .font(.secondaryText)
            .foregroundStyle(.fgSubtle)
        }
    }
}

// MARK: - Notifications

extension AppModel {
    /// A node pushed that a download of a link or gift made with this account is complete, or stopped.
    func shareTransferNoticed(_ notice: WsModel.ShareTransferNotice, on id: NodeID) {
        ShareTransfersSeen().heard(id, at: notice.at)
        post([ShareTransferNotification(notice, node: id)], on: id)
    }

    /// A linked server had no room for a download or an upload of a link or gift made with this account.
    func shareDownloadRefused(_ event: ShareDownloadRefused, on id: NodeID) {
        post([ShareTransferNotification(event, node: id)], on: id)
    }

    /// What was missed while this Mac was away. The first time on a node, nothing: what was before that is no news.
    func catchUpOnDownloads(of id: NodeID) async {
        guard nodeProtocol(for: id)?.capabilities?.contains(WsCapability.shareTransfers.rawValue) == true,
              let node = node(withID: id), let queries = queries(for: id) else { return }
        let seen = ShareTransfersSeen()
        let since = seen.last(id)
        guard case .success(let answer) = await queries.perform(
            Ws.Share.Transfer.Notices.self, .init(since: since ?? Int64(Date.now.timeIntervalSince1970))) else { return }
        seen.heard(id, at: answer.now)
        guard since != nil else { return }
        post(ShareTransferNotification.missed(answer.notices, node: id, nodeName: node.displayName), on: id)
    }

    private func post(_ notes: [ShareTransferNotification], on id: NodeID) {
        guard node(withID: id) != nil, !preferences.isMuted(id), !isShowing(.shares, of: id),
              fleet.settings.allows(.shareDownloads) else { return }
        for note in notes {
            NotificationHub.shared.post(id: note.id, title: note.title, body: note.body,
                                        sound: FleetNotice.shareDownloads.playsSound,
                                        category: NotificationHub.fleetCategory, route: .shares(id))
        }
    }
}
