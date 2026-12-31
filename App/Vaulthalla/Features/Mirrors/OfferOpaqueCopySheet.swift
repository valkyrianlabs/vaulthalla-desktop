import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// Offer a vault as an opaque copy (`mirror.opaque.offer`), the console's OfferOpaqueDialog: one of this server's own
/// vaults to one linked server whose hello names the feature, with an optional retention, after what that server will
/// hold and never gets is stated in two lists. Nothing is chosen for the person; a server that can't be offered the
/// vault now is listed as unavailable with the reason. It only creates an offer: a super admin there accepts or
/// declines. The server checks every precondition and refuses in its own code, shown in the console's words; the
/// keys step-up it asks for reads as every mirror action's does when this Mac can't give it.
struct OfferOpaqueCopySheet: View {
    var queries: NodeQueries
    /// The page's `mirror.list` rows (copies held here aren't offered; a keyed mirror blocks its server).
    var mirrored: [MirroredVault]
    /// The linked servers (`peer.list`, not unlinked).
    var peers: [OpaqueCopies.OfferPeer]

    @State private var change: MirrorChange
    @State private var vaultID: Int64?
    @State private var peerID: Int64?
    @State private var retentionText = ""
    @State private var offered: OpaqueCopy?
    /// The server the offer went to, as it was named when sent.
    @State private var offeredTo = ""
    @Environment(\.dismiss) private var dismiss

    init(queries: NodeQueries, mirrored: [MirroredVault], peers: [OpaqueCopies.OfferPeer]) {
        self.queries = queries
        self.mirrored = mirrored
        self.peers = peers
        _change = State(initialValue: MirrorChange(queries: queries))
    }

    var body: some View {
        let vaults = queries.query(Ws.Storage.Vault.List.self)
        let list = queries.query(Ws.Mirror.Opaque.List.self)
        let rows = (list.value?.links ?? []).map(OpaqueCopy.init)
        let choices = OpaqueCopies.offerable(vaults.value?.vaults ?? [], id: \.id, mirrored: mirrored)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let verdicts: [Verdict] = peers.map { peer in
            Verdict(peer: peer, why: OpaqueCopies.whyUnavailable(peer, vaultID: vaultID, rows: rows, mirrored: mirrored))
        }
        let unavailable = verdicts.filter { $0.why != nil }
        let chosen = verdicts.first { $0.peer.id == peerID && $0.why == nil }?.peer
        let retention = OpaqueCopies.retention(retentionText)
        let payload = OpaqueCopies.offerPayload(vaultID: vaultID, peer: chosen, retention: retention, rows: rows,
                                                mirrored: mirrored)
        let server = chosen?.label ?? OpaqueMirrorCopy.unnamedServer

        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(systemImage: "lock.rectangle.on.rectangle", title: OpaqueMirrorCopy.offerTitle,
                        subtitle: OpaqueMirrorCopy.offerDescription)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let offered {
                        Callout(tone: .ok, systemImage: "checkmark.circle") {
                            Text(OpaqueMirrorCopy.offered(offered.displayName, offeredTo))
                                .fontWeight(.medium)
                                .foregroundStyle(.fg)
                            Text(OpaqueMirrorCopy.offeredHint).foregroundStyle(.fgMuted)
                        }
                    } else {
                        form(vaults: vaults, choices: choices, verdicts: verdicts, unavailable: unavailable,
                             chosen: chosen, retention: retention, server: server)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 14)
                .padding(.bottom, 22)
            }
            .frame(maxHeight: 560)
            .fixedSize(horizontal: false, vertical: true)

            SheetFooter {
                if offered != nil {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                } else {
                    if change.isBusy { ProgressView().controlSize(.small) }
                    Button("Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button(OpaqueMirrorCopy.offerSubmit) {
                        guard let payload else { return }
                        Task { await offer(payload, to: server) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.accentFill)
                    .disabled(payload == nil || change.isBusy)
                }
            }
        }
        .frame(width: 560)
        .observing(vaults)
        .observing(list)
        .interactiveDismissDisabled(change.isBusy)
    }

    /// A linked server and why it can't be offered the chosen vault now (nil: it can).
    private struct Verdict: Identifiable {
        var peer: OpaqueCopies.OfferPeer
        var why: OpaqueCopies.Unavailable?
        var id: Int64 { peer.id }
    }

    @ViewBuilder
    private func form(vaults: NodeQuery<Ws.Storage.Vault.List>, choices: [WsModel.Vault],
                      verdicts: [Verdict], unavailable: [Verdict],
                      chosen: OpaqueCopies.OfferPeer?, retention: OpaqueCopies.Retention, server: String) -> some View {
        MirrorField(label: OpaqueMirrorCopy.offerVault, hint: choices.isEmpty ? nil : OpaqueMirrorCopy.offerVaultHint) {
            switch vaults.state {
            case .idle, .loading:
                ProgressView().controlSize(.small)
            case .failed(let error):
                Text(InlineProblemText.text(error)).foregroundStyle(.fgSubtle)
            case .loaded:
                if choices.isEmpty {
                    Text(OpaqueMirrorCopy.offerVaultNone).foregroundStyle(.fgSubtle)
                } else {
                    Picker(OpaqueMirrorCopy.offerVault, selection: $vaultID) {
                        Text(OpaqueMirrorCopy.offerChoose).tag(Int64?.none)
                        ForEach(choices, id: \.id) { Text($0.name).tag(Int64?.some($0.id)) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320, alignment: .leading)
                }
            }
        }
        MirrorField(label: OpaqueMirrorCopy.offerServer, hint: OpaqueMirrorCopy.offerServerHint) {
            // An unavailable server can't stay chosen: the picker then reads Choose… again.
            Picker(OpaqueMirrorCopy.offerServer, selection: Binding(get: { chosen?.id }, set: { peerID = $0 })) {
                Text(OpaqueMirrorCopy.offerChoose).tag(Int64?.none)
                ForEach(verdicts) { verdict in
                    Text(verdict.why == nil ? verdict.peer.label : OpaqueMirrorCopy.offerUnavailable(verdict.peer.label))
                        .tag(Int64?.some(verdict.peer.id))
                        .selectionDisabled(verdict.why != nil)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 320, alignment: .leading)
        }
        if !unavailable.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(OpaqueMirrorCopy.offerUnavailableTitle)
                ForEach(unavailable) { verdict in
                    (Text(verdict.peer.label).fontWeight(.medium).foregroundStyle(.fgMuted)
                        + Text(": " + (verdict.why?.sentence ?? "")))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.secondaryText)
            .foregroundStyle(.fgSubtle)
        }
        MirrorField(label: OpaqueMirrorCopy.offerRetention, hint: OpaqueMirrorCopy.offerRetentionHint,
                    error: retention.isValid ? nil : OpaqueMirrorCopy.offerRetentionInvalid) {
            TextField("", text: $retentionText)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 120)
                .accessibilityLabel(OpaqueMirrorCopy.offerRetention)
        }
        boundary(server)
        MirrorChangeNote(change: change)
    }

    /// What the other server will hold and never gets, in two lists, before Offer copy.
    private func boundary(_ server: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(OpaqueMirrorCopy.offerHoldsTitle(server))
                    .font(.bodyText.weight(.semibold))
                    .foregroundStyle(.fg)
                MirrorBullets(lines: OpaqueMirrorCopy.offerHolds)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(OpaqueMirrorCopy.offerNeverTitle(server))
                    .font(.bodyText.weight(.semibold))
                    .foregroundStyle(.fg)
                MirrorBullets(lines: OpaqueMirrorCopy.offerNever)
            }
            Text(OpaqueMirrorCopy.offerHistory)
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.surface1, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous).strokeBorder(Color.line, lineWidth: 1)
        }
    }

    private func offer(_ payload: Ws.Mirror.Opaque.Offer.Payload, to server: String) async {
        if let done = await change.run(Ws.Mirror.Opaque.Offer.self, payload, item: "offer", failed: OpaqueMirrorCopy.offerFailed,
                                       words: { OpaqueCopies.refusalSentence($0, side: .core) }) {
            offeredTo = server
            offered = OpaqueCopy(done.link)
        }
    }
}
