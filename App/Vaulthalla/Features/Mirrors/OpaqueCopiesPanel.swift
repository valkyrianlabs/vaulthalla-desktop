import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// The Mirrored Vaults page's opaque copies (the console's OpaqueCopiesPanel, `mirror.opaque.list`, server #554): a
/// vault offered to a linked server, which holds it as ciphertext only. Two parts, placed apart on the page as the
/// console places them: ``Part/waiting``, the offers linked servers made this server, with the boundary stated, to
/// Accept or Decline; and ``Part/copies``, this server's offers (Cancel offer), the copies it publishes to (how
/// publishing goes, Sync now, End copy) and the copies it holds (Remove copy). Each part is shown only while it has a
/// row. Every action the row's side and state allow is offered; the server checks again and refuses in its own code,
/// shown in the console's words (``OpaqueCopies/refusalSentence(_:side:)``). An approval this Mac can't give reads as
/// every mirror action's does. Nothing here runs without a click.
struct OpaqueCopiesPanel: View {
    enum Part { case waiting, copies }

    var queries: NodeQueries
    var part: Part

    @State private var change: MirrorChange
    @State private var ask: Ask?
    @State private var ending: OpaqueCopy?

    init(queries: NodeQueries, part: Part) {
        self.queries = queries
        self.part = part
        _change = State(initialValue: MirrorChange(queries: queries))
    }

    private enum Ask: Identifiable {
        case accept(OpaqueCopy)
        case decline(OpaqueCopy)
        case cancel(OpaqueCopy)
        case remove(OpaqueCopy)

        var id: String {
            switch self {
            case .accept(let r): "accept-\(r.id)"
            case .decline(let r): "decline-\(r.id)"
            case .cancel(let r): "cancel-\(r.id)"
            case .remove(let r): "remove-\(r.id)"
            }
        }
    }

    var body: some View {
        let supported = OpaqueCopies.supported(queries.supports(command: .mirrorOpaqueList))
        let list = supported ? queries.query(Ws.Mirror.Opaque.List.self) : nil
        let all = (list?.value?.links ?? []).map(OpaqueCopy.init)
        let rows = part == .waiting ? OpaqueCopies.waitingHere(all) : OpaqueCopies.others(all)
        let polling = OpaqueCopies.anyPublishing(all) ? MirrorPolling.running : MirrorPolling.list

        // A container that exists while empty, so the read below runs before anything shows.
        VStack(alignment: .leading, spacing: 0) {
            if !rows.isEmpty || change.problem != nil || change.notice != nil {
                Panel(title: part == .waiting ? OpaqueMirrorCopy.pendingTitle : OpaqueMirrorCopy.title,
                      subtitle: subtitle(empty: rows.isEmpty)) {
                    VStack(alignment: .leading, spacing: 12) {
                        MirrorChangeNote(change: change)
                        ForEach(rows) { row in
                            rowView(row)
                            if row.id != rows.last?.id { Divider().overlay(Color.line) }
                        }
                    }
                }
                .padding(part == .waiting ? Edge.Set.bottom : Edge.Set.vertical, 12)
            }
        }
        .task(id: "\(supported)-\(polling)") { await list?.observe(polling: polling) }
        .vaulthallaSheet(item: $ask) { ask in question(ask) }
        .vaulthallaSheet(item: $ending) { row in OpaqueEndCopySheet(row: row, queries: queries) }
        #if DEBUG
        .task(id: rows.count) { openDebugSheet(rows) }
        #endif
    }

    private func subtitle(empty: Bool) -> String? {
        guard !empty else { return nil }
        return part == .waiting ? "\(OpaqueMirrorCopy.pendingDescription) \(OpaqueMirrorCopy.noDataYet)"
            : OpaqueMirrorCopy.description
    }

    // MARK: Rows

    private func rowView(_ row: OpaqueCopy) -> some View {
        let state = OpaqueCopies.stateText(row.state)
        let publish = OpaqueCopies.publish(of: row)
        let action = OpaqueCopies.action(for: row)
        return HStack(alignment: .top, spacing: 14) {
            Image(systemName: row.side == .host ? "lock.rectangle.stack" : "lock.rectangle.on.rectangle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.accentText)
                .frame(width: 26, height: 26)
                .background(.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.accentLine, lineWidth: 1) }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(row.displayName)
                        .fontWeight(.medium)
                        .foregroundStyle(.fg)
                        .lineLimit(1)
                    Text(OpaqueCopies.sideSentence(row))
                        .foregroundStyle(.fgSubtle)
                        .lineLimit(1)
                }
                .font(.bodyText)
                HStack(spacing: 10) {
                    StatusBadge(label: OpaqueCopies.stateLabel(row), tone: state.tone.statusTone)
                    Text(facts(row).joined(separator: "  ·  "))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(row.ownerKeyFingerprint)
                }
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
                if action == .answer { note(OpaqueMirrorCopy.boundary) }
                if let end = OpaqueCopies.endNote(row) { note(end) }
                if let publish { publishLines(publish) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            buttons(row, action: action)
        }
    }

    private func facts(_ row: OpaqueCopy) -> [String] {
        var out = [OpaqueMirrorCopy.size(Format.bytes(row.sizeBytes)), OpaqueMirrorCopy.retention(row.retention)]
        if !row.ownerKeyFingerprint.isEmpty { out.append(OpaqueMirrorCopy.fingerprint(row.ownerKeyFingerprint)) }
        if row.state == .pending || row.state == .offered, let expires = row.expiresAt {
            out.append(OpaqueMirrorCopy.expires(Format.relative(epoch: expires)))
        }
        return out
    }

    private func note(_ text: String, tone: StatusTone? = nil) -> some View {
        Text(text)
            .font(.secondaryText)
            .foregroundStyle(tone?.color ?? Color.fgMuted)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    @ViewBuilder
    private func publishLines(_ publish: OpaqueCopy.Publish) -> some View {
        let text = OpaqueCopies.publishText(publish.state)
        HStack(spacing: 10) {
            StatusBadge(label: OpaqueCopies.publishLabel(publish), tone: text.tone.statusTone)
            Text(publishFacts(publish).joined(separator: "  ·  "))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.secondaryText)
        .foregroundStyle(.fgSubtle)
        .help(OpaqueCopies.publishLabel(publish))
        if let lastError = OpaqueCopies.lastError(publish) { note(lastError) }
        if OpaqueCopies.waitsOnPerson(publish) { note(OpaqueMirrorCopy.needsPerson, tone: .danger) }
        note(OpaqueMirrorCopy.history)
        if let incomplete = OpaqueCopies.incompleteNote(publish) { note(incomplete, tone: .warn) }
    }

    private func publishFacts(_ publish: OpaqueCopy.Publish) -> [String] {
        var out: [String] = []
        if let generation = publish.generation {
            out.append(OpaqueMirrorCopy.generation(generation, publish.chainGeneration))
        }
        if let at = publish.publishedAt { out.append(OpaqueMirrorCopy.lastPublished(Format.relative(epoch: at))) }
        if publish.objectsSent > 0 {
            out.append(OpaqueMirrorCopy.sent(publish.objectsSent, Format.bytes(publish.bytesSent)))
        }
        if let next = OpaqueCopies.nextAttempt(publish) {
            out.append(OpaqueMirrorCopy.nextAttempt(Format.relative(epoch: next), publish.attempts))
        } else if let notBefore = publish.notBefore {
            out.append(OpaqueMirrorCopy.retryAfter(Format.relative(epoch: notBefore)))
        }
        return out
    }

    @ViewBuilder
    private func buttons(_ row: OpaqueCopy, action: OpaqueCopies.Action?) -> some View {
        let busy = change.isBusy
        switch action {
        case .answer:
            HStack(spacing: 8) {
                Button(OpaqueMirrorCopy.decline) { ask = .decline(row) }
                    .disabled(busy)
                Button(OpaqueMirrorCopy.accept) { ask = .accept(row) }
                    .buttonStyle(.borderedProminent)
                    .tint(.accentFill)
                    .disabled(busy)
                    .overlay { if change.working == "opaque-\(row.id)" { ProgressView().controlSize(.small) } }
            }
        case .cancel:
            Button(OpaqueMirrorCopy.cancel) { ask = .cancel(row) }
                .disabled(busy)
        case .remove:
            Button(OpaqueMirrorCopy.remove) { ask = .remove(row) }
                .disabled(busy)
        case .sync:
            HStack(spacing: 8) {
                Button {
                    Task { await sync(row) }
                } label: {
                    HStack(spacing: 6) {
                        if change.working == "opaque-\(row.id)" { ProgressView().controlSize(.small) }
                        Text(OpaqueMirrorCopy.syncNow)
                    }
                }
                .disabled(busy || !OpaqueCopies.maySyncNow(row))
                if OpaqueCopies.mayEnd(row) {
                    Button(OpaqueMirrorCopy.end) { ending = row }
                        .disabled(busy)
                }
            }
        case nil:
            EmptyView()
        }
    }

    // MARK: Questions

    @ViewBuilder
    private func question(_ ask: Ask) -> some View {
        switch ask {
        case .accept(let row):
            MirrorQuestionSheet(systemImage: "tray.and.arrow.down", title: OpaqueMirrorCopy.acceptTitle(row.displayName),
                                message: OpaqueMirrorCopy.acceptBody(OpaqueCopies.serverName(row)),
                                confirmLabel: OpaqueMirrorCopy.accept) {
                Task {
                    await run(Ws.Mirror.Opaque.Accept.self, OpaqueCopies.acceptPayload(row), row: row,
                              failed: OpaqueMirrorCopy.acceptFailed) {
                        .init(title: OpaqueMirrorCopy.accepted($0.link.displayName), hint: OpaqueMirrorCopy.acceptedHint)
                    }
                }
            }
        case .decline(let row):
            MirrorQuestionSheet(systemImage: "xmark.circle", title: OpaqueMirrorCopy.declineTitle(row.displayName),
                                message: OpaqueMirrorCopy.declineBody(OpaqueCopies.serverName(row)),
                                confirmLabel: OpaqueMirrorCopy.decline, destructive: true) {
                Task {
                    await run(Ws.Mirror.Opaque.Decline.self, OpaqueCopies.declinePayload(row), row: row,
                              failed: OpaqueMirrorCopy.declineFailed) {
                        .init(title: OpaqueMirrorCopy.declined($0.link.displayName))
                    }
                }
            }
        case .cancel(let row):
            MirrorQuestionSheet(systemImage: "xmark.circle", title: OpaqueMirrorCopy.cancelTitle(row.displayName),
                                message: OpaqueMirrorCopy.cancelBody(OpaqueCopies.serverName(row)),
                                confirmLabel: OpaqueMirrorCopy.cancel, cancelLabel: OpaqueMirrorCopy.keepOffer,
                                destructive: true) {
                Task {
                    await run(Ws.Mirror.Opaque.Cancel.self, OpaqueCopies.cancelPayload(row), row: row,
                              failed: OpaqueMirrorCopy.cancelFailed) {
                        .init(title: OpaqueMirrorCopy.cancelled($0.link.displayName))
                    }
                }
            }
        case .remove(let row):
            MirrorQuestionSheet(systemImage: "trash", title: OpaqueMirrorCopy.removeTitle(row.displayName),
                                message: OpaqueMirrorCopy.removeBody(OpaqueCopies.serverName(row)),
                                confirmLabel: OpaqueMirrorCopy.remove, destructive: true) {
                Task {
                    await run(Ws.Mirror.Opaque.Remove.self, OpaqueCopies.removePayload(row), row: row,
                              failed: OpaqueMirrorCopy.removeFailed) {
                        .init(title: OpaqueMirrorCopy.removed($0.link.displayName))
                    }
                }
            }
        }
    }

    private func sync(_ row: OpaqueCopy) async {
        await run(Ws.Mirror.Opaque.Sync.self, OpaqueCopies.syncPayload(row), row: row,
                  failed: OpaqueMirrorCopy.syncFailed) {
            .init(title: OpaqueMirrorCopy.syncStarted($0.link.displayName))
        }
    }

    /// Sends one action for `row`; a typed refusal reads in the console's words for the row's side.
    private func run<R: WsRequest>(_ request: R.Type, _ payload: R.Payload, row: OpaqueCopy, failed: String,
                                   notice: (R.Response) -> MirrorChange.Notice) async where R.Payload: Decodable {
        let side = row.side
        if let done = await change.run(R.self, payload, item: "opaque-\(row.id)", failed: failed,
                                       words: { OpaqueCopies.refusalSentence($0, side: side) }) {
            change.notice = notice(done)
        }
    }

    #if DEBUG
    /// `-VHDebugMirrorSheet opaque-accept|opaque-cancel|opaque-remove|opaque-end` (DebugSnapshot).
    private func openDebugSheet(_ rows: [OpaqueCopy]) {
        guard ask == nil, ending == nil else { return }
        switch MirrorDebugSheet.requested {
        case "opaque-accept": if let r = rows.first(where: { OpaqueCopies.action(for: $0) == .answer }) { ask = .accept(r) }
        case "opaque-cancel": if let r = rows.first(where: { OpaqueCopies.action(for: $0) == .cancel }) { ask = .cancel(r) }
        case "opaque-remove": if let r = rows.first(where: { OpaqueCopies.action(for: $0) == .remove }) { ask = .remove(r) }
        case "opaque-end": if let r = rows.first(where: OpaqueCopies.mayEnd) { ending = r }
        default: break
        }
    }
    #endif
}
