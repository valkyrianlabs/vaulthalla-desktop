import SwiftUI

extension View {
    /// Words that say something is wrong: tinted, and with the tone's symbol before them, so that the colour is never the
    /// only sign of it.
    func toned(_ tone: StatusTone) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            StatusSymbol(tone: tone).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            self
        }
        .foregroundStyle(tone.color)
    }
}
