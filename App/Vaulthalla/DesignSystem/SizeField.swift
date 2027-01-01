import SwiftUI
import VHCore

/// A size, typed as an amount and a unit. A limit from before sizes counted in 1000 stands there in GiB, and what that is in GB
/// is said below it.
struct SizeField: View {
    var title: String
    @Binding var size: SizeEntry
    var prompt: String
    var width: CGFloat = 140
    var onSubmit: () -> Void = {}

    var body: some View {
        LabeledContent(title) {
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 6) {
                    TextField(title, text: $size.amount, prompt: Text(prompt))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: width)
                        .onSubmit(onSubmit)
                    Picker("Unit", selection: $size.unit) { ForEach(size.choices) { Text($0.rawValue).tag($0) } }
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel("Unit of \(title)")
                }
                if let note = size.note { Text(note).font(.secondaryText).foregroundStyle(.fgSubtle) }
            }
        }
    }
}
