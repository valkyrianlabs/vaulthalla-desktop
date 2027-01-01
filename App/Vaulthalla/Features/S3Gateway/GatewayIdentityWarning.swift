import SwiftUI
import VHContract
import VHNodes

/// The S3 gateway's warning wherever a gateway credential or bucket reaches a protected vault (the server's
/// design/core/identity-gates.md): the gateway can't ask a person for an identity check, so it bypasses the identity
/// layer. The node's own sentences come first (its answers' `warnings`); a protected vault the node said nothing about
/// still gets the same sentence. Nothing shows while no protected vault is reached.
struct GatewayIdentityWarning: View {
    /// What the node's answers said.
    var warnings: [String]
    /// The protected vaults the gateway reaches here (their `identity_check` allows the S3 gateway, or is unknown).
    var protectedVaults: [String]

    var body: some View {
        let sentences = Self.sentences(warnings, protectedVaults: protectedVaults)
        if !sentences.isEmpty {
            Callout(tone: .warn, systemImage: "exclamationmark.shield.fill") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(sentences, id: \.self) { sentence in
                        Text(sentence)
                            .font(.bodyText.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !protectedVaults.isEmpty {
                        Text("Protected vaults it reaches: \(protectedVaults.joined(separator: ", ")). Anyone with a key that reaches them reads their files without an identity check, agents included.")
                            .font(.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    /// The node's sentences without repeats, or the server's own sentence when it sent none for a protected vault.
    static func sentences(_ warnings: [String], protectedVaults: [String]) -> [String] {
        var seen = Set<String>()
        let unique = warnings.filter { seen.insert($0).inserted }
        if unique.isEmpty, !protectedVaults.isEmpty { return [IdentityCheckCopy.s3Warning] }
        return unique
    }

    /// The names of `vaults` among `ids` that ask for an identity check.
    static func protectedNames(_ vaults: [WsModel.Vault], ids: Set<Int64>) -> [String] {
        vaults.filter { ids.contains($0.id) && $0.identityCheck?.required == true }.map(\.name).sorted()
    }
}
