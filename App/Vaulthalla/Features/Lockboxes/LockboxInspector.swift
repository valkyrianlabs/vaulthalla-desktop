import SwiftUI
import VHNodes

/// The selected lockbox: where it stands, who can open it, what happens next, and its history. Never an answer: those
/// show only in the open sheet.
struct LockboxInspector: View {
    var row: LockboxRow
    /// Where this Mac keeps the key (Secure Enclave or software), when it holds one.
    var keyName: String?
    var working: Bool
    var onOpen: () -> Void
    var onSendAgain: () -> Void
    var onRevoke: () -> Void
    var onDelete: () -> Void

    private static let termWidth: CGFloat = 118

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header

                ShareInspectorSection("Request") {
                    DefinitionList(items: request, termWidth: Self.termWidth)
                }

                if let submitted {
                    ShareInspectorSection("Answered from") {
                        DefinitionList(items: submitted, termWidth: Self.termWidth)
                    }
                }

                ShareInspectorSection("History") {
                    DefinitionList(items: history, monospacedValues: ["ID"], termWidth: Self.termWidth)
                }
            }
            .padding(16)
        }
    }

    // MARK: Parts

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                LockboxGlyph(row: row, size: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.fg)
                        .lineLimit(2)
                    StatusBadge(label: row.stateLabel, tone: row.tone.statusTone)
                }
            }
            .accessibilityElement(children: .combine)
            Text(row.stateDetail)
                .font(.callout)
                .foregroundStyle(.fgMuted)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if row.canOpen {
                    Button("Open…", systemImage: "lock.open", action: onOpen)
                        .buttonStyle(.borderedProminent)
                        .help("Open the answer with Touch ID or your Mac's password")
                }
                if row.canSendAgain {
                    Button("Send Again…", action: onSendAgain)
                        .help("Ask the same questions with a new link")
                }
                if row.canRevoke {
                    Button("Revoke…", role: .destructive, action: onRevoke)
                }
                if row.canDelete {
                    Button("Remove…", role: .destructive, action: onDelete)
                }
            }
            .controlSize(.small)
            .disabled(working)
        }
    }

    private var request: [(term: String, value: String)] {
        var items: [(term: String, value: String)] = [
            ("State", row.stateLabel),
            ("Opens on", row.opener.text),
        ]
        if row.opener == .thisMac, let keyName { items.append(("Key", keyName)) }
        switch row.deadline {
        case .linkCloses(let date): items.append(("Link works until", LockboxDate.moment(date)))
        case .answerWiped(let date): items.append(("Answer kept until", LockboxDate.moment(date)))
        case .none: break
        }
        return items
    }

    /// Where the answer came from, as the node recorded it at seal time.
    private var submitted: [(term: String, value: String)]? {
        var items: [(term: String, value: String)] = []
        if let address = row.lockbox.submitterAddress, !address.isEmpty { items.append(("Address", address)) }
        if let agent = row.lockbox.submitterUserAgent, !agent.isEmpty { items.append(("Browser", agent)) }
        return items.isEmpty ? nil : items
    }

    private var history: [(term: String, value: String)] {
        var items: [(term: String, value: String)] = [("Created", LockboxDate.moment(row.created))]
        if let sealed = row.sealed { items.append(("Answered", LockboxDate.moment(sealed))) }
        if let closed = row.closed { items.append(("Closed", LockboxDate.moment(closed))) }
        items.append(("ID", row.id))
        return items
    }
}
