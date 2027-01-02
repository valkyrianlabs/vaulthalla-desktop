import SwiftUI

/// The type scale, shared with the web console. Pick a role, never a size: a system text style (`.caption`, `.callout`)
/// is 10 to 12 pt on macOS, which is what made the app read small.
///
/// Digits that change get `.monospacedDigit()`. Monospaced is only for codes, exact values and paths.
extension Font {
    /// The name of the page: once per page.
    static let pageTitle = Font.system(size: 32, weight: .semibold)
    /// The title of a panel, a sheet, an inspector or a card, and the figure a tile is about.
    static let groupTitle = Font.system(size: 19, weight: .semibold)
    /// What the page says: sentences, names, values.
    static let bodyText = Font.system(size: 14)
    /// What supports it: notes, hints, chips and the cells of dense tables.
    static let secondaryText = Font.system(size: 13)
    /// The small label over a value or a group. Uppercase labels use `eyebrow()`, which also sets the tracking.
    static let eyebrowText = Font.system(size: 11, weight: .medium)

    /// Codes, exact values and paths, in the sizes of the roles above.
    static let bodyCode = Font.system(size: 14, design: .monospaced)
    static let secondaryCode = Font.system(size: 13, design: .monospaced)
    static let groupCode = Font.system(size: 19, design: .monospaced)
    /// A code a person reads out or compares with another screen.
    static let displayCode = Font.system(size: 32, weight: .semibold, design: .monospaced)
}

extension View {
    /// A tracked uppercase label (pass the text already uppercased).
    func eyebrow() -> some View {
        font(.eyebrowText).tracking(0.8)
    }
}

/// The logo and the name, as the web console's sidebar has them.
struct Brand: View {
    var body: some View {
        HStack(spacing: 10) {
            if let logo = Self.logo {
                Image(nsImage: logo)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 30, height: 30)
                    .shadow(color: .accentFill.opacity(0.25), radius: 5)
                    .accessibilityHidden(true)
            }
            Wordmark(size: 16)
        }
    }

    private static let logo = Bundle.main.url(forResource: "Logo", withExtension: "png").flatMap(NSImage.init(contentsOf:))
}

/// "Vaulthalla" set as a wordmark: Helvetica Neue Regular, slightly tracked. Never a serif (Cooper, 2026-12-31).
/// In a sentence the name is ordinary text.
struct Wordmark: View {
    var size: CGFloat = 19

    var body: some View {
        Text("Vaulthalla")
            .font(.custom("Helvetica Neue", fixedSize: size))
            .fontWeight(.regular)
            .tracking(size * 0.06)
            .foregroundStyle(.fg)
    }
}
