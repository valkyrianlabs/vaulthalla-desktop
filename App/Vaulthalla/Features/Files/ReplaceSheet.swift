import SwiftUI
import VHContract
import VHNodes
import VHTransport

/// Names an upload wants are taken: one answer for all of them. Closing it cancels the upload.
struct ReplaceSheet: View {
    var question: ReplaceQuestion
    /// nil: cancel the upload.
    var answer: (ReplaceChoice?) -> Void
    @State private var isWorking = false

    var body: some View {
        let taken = question.taken
        let one = taken.count == 1 ? taken[0] : nil
        let replaceable = question.replaceable
        let isUnchanged = question.isUnchanged
        MirrorActionSheet(systemImage: isUnchanged ? "checkmark" : "arrow.triangle.2.circlepath", title: ReplaceText.title(taken),
                          description: description(one: one != nil, isUnchanged: isUnchanged)) {
            if let one {
                ReplacePair(file: one)
            } else {
                ReplaceList(taken: taken)
            }
            if question.isComparing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Comparing the contents. You don’t have to wait for it.")
                }
                .font(.secondaryText)
                .foregroundStyle(.fgMuted)
            }
            if one == nil {
                ForEach(ReplaceText.summary(taken), id: \.self) { ReplaceLine(note: $0) }
            }
            if let note = question.keptNote { ReplaceLine(note: note) }
            if question.others > 0 {
                Text(question.others == 1 ? "1 other file is new here." : "\(question.others) other files are new here.")
                    .font(.secondaryText)
                    .foregroundStyle(.fgMuted)
            }
            if question.offersNeverAsk || question.offersVersions {
                HStack(spacing: 18) {
                    if question.offersNeverAsk {
                        Button(question.neverAskIsForThisVault ? "Replace and Don’t Ask Me Again in This Vault" : "Replace and Don’t Ask Me Again") {
                            work { if await question.neverAskAgain() { answer(.replace) } }
                        }
                    }
                    if question.offersVersions {
                        Button("Keep Earlier Versions in This Vault") { work { await question.keepVersions() } }
                    }
                }
                .buttonStyle(.link)
                .font(.bodyText)
                .disabled(isWorking)
            }
            if let problem = question.problem { ReplaceLine(note: .init(isWarning: true, text: problem)) }
        } buttons: {
            Button("Cancel", role: .cancel) { answer(nil) }
                .keyboardShortcut(.cancelAction)
            if replaceable > 0 {
                Button("Keep Both") { answer(.keepBoth) }
                Button(isUnchanged ? "Done" : "Replace") { answer(.replace) }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Keep Both") { answer(.keepBoth) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .task { await question.compare() }
        .interactiveDismissDisabled()
    }

    private func work(_ action: @escaping () async -> Void) {
        isWorking = true
        Task {
            await action()
            isWorking = false
        }
    }

    private func description(one: Bool, isUnchanged: Bool) -> String? {
        if isUnchanged {
            return one ? "With the same content. There is nothing to upload."
                : "With the same content. They don’t have to be uploaded again."
        }
        return one ? nil : "Your answer applies to all \(question.taken.count.formatted()) files."
    }
}

private struct ReplaceLine: View {
    var note: ReplaceNote

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            if note.isWarning { Image(systemName: "exclamationmark.triangle.fill").accessibilityLabel("Warning") }
            Text(note.text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.secondaryText)
        .foregroundStyle(note.isWarning ? StatusTone.warn.color : Color.fgMuted)
    }
}

private struct ReplacePair: View {
    var file: TakenFile

    var body: some View {
        VStack(spacing: 0) {
            row("Here now", ReplaceText.there(file.check))
            Divider()
            row("Your file", ReplaceText.incoming(file))
        }
        .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.line, lineWidth: 1) }
        if let note = ReplaceText.note(file.check), file.check.same != WsModel.ReplaceCheck.Same.now {
            ReplaceLine(note: note)
        }
    }

    private func row(_ label: String, _ text: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.fgMuted)
            Spacer(minLength: 12)
            Text(text).foregroundStyle(.fg).monospacedDigit()
        }
        .font(.bodyText)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }
}

private struct ReplaceList: View {
    var taken: [TakenFile]
    private static let listed = 50

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(taken.prefix(Self.listed), id: \.check.name) { file in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.check.name)
                            .foregroundStyle(.fg)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(file.check.name)
                        if let note = ReplaceText.note(file.check) {
                            Text(note.text)
                                .font(.secondaryText)
                                .foregroundStyle(note.isWarning ? StatusTone.warn.color : Color.fgMuted)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                }
                if taken.count > Self.listed {
                    Text("and \(taken.count - Self.listed) more")
                        .foregroundStyle(.fgMuted)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                }
            }
            .font(.bodyText)
        }
        .frame(height: min(CGFloat(taken.count) * 46, 230))
        .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.line, lineWidth: 1) }
    }
}
