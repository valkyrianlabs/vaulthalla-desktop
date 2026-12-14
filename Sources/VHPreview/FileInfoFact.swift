public import Foundation

/// One line of the info sidebar: a term and its value, formatted by the app (sizes and dates follow the Mac's locale).
/// The same model for a vault on a server (VHNodes' `FileInfoFacts`) and a vault this Mac holds (VHVault's
/// `DesktopVaultFacts`).
///
/// Part of the Swift mirror of vaulthalla-server's preview contract (``PreviewContract``): the details a preview gives
/// about a file. Once that contract is a shared C library linked as a binary target (design/lite-node.md, rule 4), its
/// binding replaces this module's types here, in one place.
public struct FileInfoFact: Equatable, Sendable {
    public enum Value: Equatable, Sendable {
        case text(String)
        case bytes(Int64)
        case date(Date)
        /// A camera's clock reading with no time zone (a photo's "taken" time), held as that reading in GMT: shown as
        /// written, never moved into the Mac's time zone (VHNodes' `PhotoFacts.wallClockStyle`).
        case wallClock(Date)
    }

    public var term: String
    public var value: Value

    public init(_ term: String, _ value: Value) {
        self.term = term
        self.value = value
    }
}
