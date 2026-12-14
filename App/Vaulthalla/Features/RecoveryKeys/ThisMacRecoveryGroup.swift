import SwiftUI
import VHCloud
import VHVault

/// Recovery Keys' "This Mac" group: the vaults this Mac holds itself (Desktop-held vaults, the local space of
/// design/lite-node.md), from this Mac's own records, shown only with ``DesktopVaultsFeature`` on, whatever Vaulthalla
/// Cloud shows. Display and navigation only: their keys are made and kept on this Mac and are recoverable through the
/// account recovery key's envelopes (design/desktop-vaults.md), which is what each line reports, from Vaulthalla Cloud's
/// view of that coverage (`CloudModel.coverage`; nil while the cloud section doesn't show); or, for a vault in the
/// person's own bucket, through its own recovery kit, confirmed saved before the vault was made (design/lite-node.md,
/// step 6). Nothing here exports, backs
/// up or reads a key; 1Password key backup stays for vaults on paired servers.
struct ThisMacRecoveryGroup: View {
    var cloud: CloudModel?
    var desktop: DesktopVaultsModel

    @Environment(AppModel.self) private var app

    var body: some View {
        let held = desktop.held
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("THIS MAC")
                    .font(.caption2.weight(.semibold))
                    .tracking(0.8)
                    .foregroundStyle(.fgSubtle)
                Spacer()
                Button("This Mac’s Vaults") { app.showThisMacVaults() }
                    .controlSize(.small)
                if cloud != nil {
                    Button("Recovery Key…") { app.showCloud(.recoveryKey) }
                        .controlSize(.small)
                }
            }
            if held.isEmpty {
                Text("This Mac holds no vaults of its own.")
                    .font(.callout)
                    .foregroundStyle(.fgSubtle)
            } else {
                ForEach(held) { record in
                    let line = desktop.inOwnBucket(record.uid)
                        ? ThisMacRecoveryLine(kitSavedIn: record.kitSavedIn, unfinished: record.creationUnfinished)
                        : ThisMacRecoveryLine(record: record, coverage: cloud?.coverage[record.uid],
                                              ownStorage: desktop.hasLeft(record.uid), linked: cloud?.phase == .linked)
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(record.name).foregroundStyle(.fg)
                            Text(line.detail)
                                .font(.caption)
                                .foregroundStyle(.fgSubtle)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        StatusBadge(label: line.label, tone: line.tone)
                    }
                }
            }
        }
        .padding(12)
        .background(.surface1, in: RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous))
    }
}

/// One Mac-held vault's recovery in words, from what the app already knows: the cloud's report of the account recovery
/// key's envelopes for the vault (per key version), never a guess.
nonisolated struct ThisMacRecoveryLine {
    let label: String
    let tone: StatusTone
    let detail: String

    /// A vault in the person's own bucket: its own recovery kit, confirmed (read back, opening the vault's envelope)
    /// before anything of it was stored. This Mac keeps no copy of the kit, so it can't check it again.
    /// `unfinished`: the vault's creation isn't finished (the envelope its kit opens isn't confirmed in its bucket yet),
    /// so the kit doesn't cover it yet.
    init(kitSavedIn: DesktopVaultKitPlace?, unfinished: Bool) {
        let saved = switch kitSavedIn {
        case .onePassword?: "saved in 1Password"
        case .file?: "a file you saved"
        case nil: "kept by you"
        }
        guard !unfinished else {
            label = "Not covered yet"
            tone = .warn
            detail = "Its creation isn't finished: its key isn't in your bucket yet, so its recovery kit (\(saved)) can't recover it yet. Keep Vaulthalla open while it finishes, or see This Mac \u{25B8} Vaults."
            return
        }
        label = "Recovery kit"
        tone = .ok
        detail = "Storage in your own bucket. Recoverable without this Mac with its own recovery kit (\(saved)) and the bucket. If this Mac and the kit are both lost, nobody can open it."
    }

    init(record: DesktopVaultRecord, coverage: CloudRecoveryCoverage?, ownStorage: Bool, linked: Bool) {
        let storage = ownStorage ? "Storage in your own account. " : ""
        guard let coverage else {
            label = "Not checked"
            tone = .unknown
            detail = storage + (linked
                ? "Vaulthalla Cloud hasn’t reported its recovery yet. Its keys are kept on this Mac."
                : "Link this Mac to Vaulthalla Cloud to see whether your recovery key covers it. Its keys are kept on this Mac.")
            return
        }
        let missing = coverage.accountKey?.missingVersions ?? coverage.missingVersions
        if coverage.accountKey?.covered == true {
            label = "Recovery key"
            tone = .ok
            detail = storage + "Every key version is recoverable with your account recovery key, without this Mac."
        } else if !missing.isEmpty {
            label = "Not covered"
            tone = .warn
            let versions = missing.sorted().map { "v\($0)" }.joined(separator: ", ")
            detail = storage + "Your recovery key doesn’t cover \(versions) yet. Until it does, those keys are only on this Mac."
        } else if coverage.ready {
            label = "Other recipient"
            tone = .info
            detail = storage + "Recoverable through another recipient, not your current account recovery key."
        } else {
            label = "Not ready"
            tone = .warn
            detail = storage + "Its recovery isn’t set up yet. Until it is, its keys are only on this Mac."
        }
    }
}
