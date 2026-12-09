import SwiftUI
import VHContract
import VHCore
import VHNodes

/// Ends an accepted opaque copy on its key owner (`mirror.opaque.end {link, remove_copy}`), as the console's
/// EndOpaqueCopyDialog: the two choices are explicit, each with its consequence, and neither is chosen for the person,
/// so End copy stays disabled until one is. Removing it there is a data-destroy step-up on the server: a step-up this
/// Mac can't give reads as every mirror action's does. The row then shows Ending until the other server is told.
struct OpaqueEndCopySheet: View {
    var row: OpaqueCopy

    @State private var choice: OpaqueCopies.EndChoice?
    @State private var answer: Ws.Mirror.Opaque.End.Response?
    @State private var end: NodeMutation<Ws.Mirror.Opaque.End>

    init(row: OpaqueCopy, queries: NodeQueries) {
        self.row = row
        _end = State(initialValue: NodeMutation(Ws.Mirror.Opaque.End.self, on: queries,
                                                invalidating: MirrorActions.invalidating + OpaqueCopies.invalidating))
    }

    var body: some View {
        let server = OpaqueCopies.serverName(row)
        MirrorActionSheet(destructive: true, systemImage: "nosign", title: OpaqueMirrorCopy.endTitle(row.displayName),
                          description: answer == nil ? OpaqueMirrorCopy.endBody(server) : nil) {
            if let answer {
                let ended = OpaqueCopy(answer.link)
                MirrorOutcome(label: OpaqueMirrorCopy.endStarted(ended.displayName), tone: .neutralTone) {
                    if let note = OpaqueCopies.endNote(ended) { Text(note).foregroundStyle(.fgMuted) }
                }
            } else {
                MirrorChoiceCards(legend: OpaqueMirrorCopy.endLegend(server), options: [
                    .init(value: .remove, title: OpaqueMirrorCopy.endRemove, hint: OpaqueMirrorCopy.endRemoveHint(server)),
                    .init(value: .keep, title: OpaqueMirrorCopy.endKeep, hint: OpaqueMirrorCopy.endKeepHint(server)),
                ], selection: $choice)
                MirrorRefusal(title: OpaqueMirrorCopy.endFailed, error: end.error,
                              words: { OpaqueCopies.refusalSentence($0, side: .core) })
            }
        } buttons: {
            if answer != nil {
                MirrorCloseButton(label: MirrorCopy.done)
            } else {
                MirrorCloseButton(label: OpaqueMirrorCopy.keepCopying, disabled: end.isRunning)
                MirrorActionButton(label: OpaqueMirrorCopy.endConfirm, destructive: true, running: end.isRunning,
                                   enabled: choice != nil) {
                    Task { await submit() }
                }
            }
        }
        .serverConfirmation(end, title: OpaqueMirrorCopy.endTitle(row.displayName),
                            confirmLabel: OpaqueMirrorCopy.endConfirm, role: .destructive)
        .interactiveDismissDisabled(end.isRunning)
    }

    private func submit() async {
        guard let choice else { return }
        answer = await end.run(OpaqueCopies.endPayload(row, choice))
    }
}
