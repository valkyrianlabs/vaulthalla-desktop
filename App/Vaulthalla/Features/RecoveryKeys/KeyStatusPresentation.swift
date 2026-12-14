import SwiftUI
import VHCore
import VHKeyBackup
import VHNodes
import VHOnePassword

/// How a vault's backup state reads: a word, a tone (never green for unknown) and a sentence.
nonisolated extension VaultKeyRow {
    var stateLabel: String {
        switch status {
        case .backedUp: "Backed up"
        case .needsBackup: "Needs backup"
        case .rotating: "Rotating"
        case .mismatch: "Mismatch"
        case .keyUnavailable: "Key unavailable"
        case .unknown: "Unknown"
        }
    }

    var stateTone: StatusTone {
        switch status {
        case .backedUp: .ok
        case .needsBackup: .warn
        case .rotating(let missing): missing.isEmpty ? .info : .warn
        case .mismatch, .keyUnavailable: .danger
        case .unknown: .unknown
        }
    }

    var stateDetail: String {
        let toStore = attestationsToStore
        guard toStore.isEmpty else {
            return stateWords + " 1Password lacks \(nodeName)'s attestation of \(Self.versionWords(toStore)); Back Up Now adds it without moving a key."
        }
        return stateWords
    }

    private var stateWords: String {
        switch status {
        case .backedUp(let confirmed):
            if !onePasswordChecked { return "\(nodeName) recorded a backup of key version \(daemon.version)." }
            return confirmed ? "1Password holds key version \(daemon.version) and every older version the vault still needs."
                : "1Password holds the key; \(nodeName) hasn't recorded the backup yet. Back Up Now records it without moving the key."
        case .needsBackup(.neverBackedUp):
            return onePasswordChecked ? "1Password holds no backup of this vault's key."
                : "\(nodeName) has no record of a backup of this vault's key."
        case .needsBackup(.newVersion(let version)):
            return "The key rotated to version \(version), which isn't backed up yet."
        case .needsBackup(.missingVersions(let versions)):
            return "Older key \(Self.versionWords(versions)) the vault still needs \(versions.count == 1 ? "is" : "are") missing from 1Password."
        case .needsBackup(.currentNotPromoted):
            return "1Password holds version \(daemon.version), but the item still names an older version as current."
        case .rotating(let missing):
            return missing.isEmpty
                ? "A key rotation is under way. 1Password holds the new key and the old one files still need."
                : "A key rotation is under way and \(Self.versionWords(missing)) isn't in 1Password yet. Back up now: the old key stays in the item."
        case .mismatch(let reason):
            switch reason {
            case .keyCheckDiffers(let version):
                return "1Password holds a different key for version \(version) than \(nodeName) uses. Nothing is synced over it; check the item."
            case .itemAheadOfDaemon(let item, let daemon):
                return "1Password holds key version \(item), newer than \(nodeName)'s \(daemon). Was the node's database restored from an older backup?"
            case .wrongItem:
                return "The 1Password item belongs to another vault."
            case .damaged(let issues):
                return "The 1Password item looks edited or damaged: \(issues.joined(separator: "; "))."
            }
        case .keyUnavailable(let unavailable):
            let what = "\(nodeName) can't use \(Self.versionWords(unavailable.versions)) of this vault's key (\(Self.reasonWords(unavailable.reason))), so the vault doesn't run."
            switch unavailable.backup {
            case .complete: return what + " 1Password holds \(unavailable.versions.count == 1 ? "it" : "them"): restore from 1Password."
            case .partial(let missing): return what + " 1Password holds some of them; \(Self.versionWords(missing)) \(missing.count == 1 ? "is" : "are") missing."
            case .none: return what + " 1Password holds no usable backup of \(unavailable.versions.count == 1 ? "it" : "them")."
            case .notChecked: return what + " Check 1Password for a backup."
            }
        case .unknown:
            return "\(nodeName) isn't connected; the backup state is unknown until it is."
        }
    }

    /// ``RecoveryAssurance/detail(nodeName:fromNode:canBackUpAgain:)`` for this row.
    var assuranceDetail: String {
        let fromNode = attestationSources.filter { $0.source == .node && daemon.requiredVersions.contains($0.version) }
            .map(\.version)
        return recoveryAssurance?.detail(nodeName: nodeName, fromNode: fromNode,
                                         canBackUpAgain: !unattestedButReadable.isEmpty) ?? ""
    }

    /// Where a restore takes each version's attestation from, in one quiet line: "Attestations: v3 from 1Password;
    /// v2 from Home lab's records; v1 none (salvage only)". nil with nothing to send.
    var attestationSummary: String? {
        let sources = attestationSources
        guard !sources.isEmpty else { return nil }
        func versions(_ source: AttestationSource) -> String? {
            let list = sources.filter { $0.source == source }.map { "v\($0.version)" }
            return list.isEmpty ? nil : list.joined(separator: ", ")
        }
        let parts = [
            versions(.backup).map { "\($0) from 1Password" },
            versions(.node).map { "\($0) from \(nodeName)'s records" },
            versions(.none).map { "\($0) none (salvage only)" },
        ].compactMap { $0 }
        return "Attestations: " + parts.joined(separator: "; ")
    }

    /// The tooltip on ``attestationSummary``.
    var attestationSummaryHelp: String {
        "A restore sends 1Password's attestation when it has one. Where it has none, \(nodeName)'s own record of it fills in; \(nodeName) checks it against the key either way."
    }

    /// The first 8 hex digits: enough to compare by eye, never the key.
    var shortCheck: String {
        guard let check = daemon.keyCheck, !check.isEmpty else { return "—" }
        return String(check.prefix(8))
    }

    var lastBackedUp: Date? { item?.backedUpAt ?? daemon.exportedAt }

    var sortVault: String { vaultName.lowercased() }
    var sortNode: String { nodeName.lowercased() }
    var sortState: Int {
        switch status {
        case .keyUnavailable: 0
        case .mismatch: 1
        case .needsBackup: 2
        case .rotating: 3
        case .unknown: 4
        case .backedUp: 5
        }
    }
    var sortBackedUp: Double { lastBackedUp?.timeIntervalSince1970 ?? 0 }

    static func versionWords(_ versions: [Int], capitalized: Bool = false) -> String {
        let list = versions.map { "v\($0)" }
        let word = capitalized ? "Version" : "version"
        return versions.count == 1 ? "\(word) \(versions[0])" : "\(word)s \(list.joined(separator: ", "))"
    }

    static func reasonWords(_ reason: String) -> String {
        switch reason {
        case "key_missing": "no key record"
        case "key_unsealable": "it doesn't unseal on this host"
        case "version_missing": "a version its files need is gone"
        default: Format.words(reason).lowercased()
        }
    }
}

nonisolated extension RecoveryAssurance {
    var label: String {
        switch self {
        case .guaranteed: "Guaranteed recovery"
        case .bestEffort: "Best effort only"
        }
    }

    var tone: StatusTone {
        switch self {
        case .guaranteed: .ok
        case .bestEffort: .warn
        }
    }

    /// What it means. `fromNode`: versions whose attestation comes from the node's records (1Password has none);
    /// `canBackUpAgain` when backing up again would add the missing ones (the node still reads those versions).
    func detail(nodeName: String, fromNode: [Int], canBackUpAgain: Bool) -> String {
        switch self {
        case .guaranteed:
            let what = "Every key version the vault needs has the node's attestation, a public signature that reveals nothing about the key. The node restores them as the vault's own."
            guard !fromNode.isEmpty else { return what }
            return what + " For \(VaultKeyRow.versionWords(fromNode)) it comes from \(nodeName)'s records until 1Password stores it."
        case .bestEffort(let versions):
            let what = "\(VaultKeyRow.versionWords(versions, capitalized: true)) \(versions.count == 1 ? "has" : "have") no attestation in 1Password or on \(nodeName). Without one the node can't prove the key is the vault's and won't restore it; only a salvage can use it."
            return canBackUpAgain ? what + " Back up again to add it." : what
        }
    }
}

extension View {
    /// On the Recovery Keys sidebar rows: vaults that need attention (a missing or stale backup, a mismatch, an
    /// unusable key), for one node or all of them. Hidden at 0.
    func recoveryKeysBadge(section: NodeSection? = nil, node: Node? = nil) -> some View {
        modifier(RecoveryKeysBadge(applies: section == nil || section == .recoveryKeys, node: node))
    }
}

private struct RecoveryKeysBadge: ViewModifier {
    var applies: Bool
    var node: Node?

    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        if applies {
            content.badge(min(model.recoveryKeys.attentionCount(for: node), 9_999))
        } else {
            content
        }
    }
}

/// How a vault's copy relates to other paired nodes' copies of it (desktop#175), in plain words.
nonisolated extension VaultKeyRow {
    /// One short line under the vault's name in the table; nil for a vault no other paired node holds.
    var linkCaption: String? {
        switch link {
        case .alone: nil
        case .mirror(let core): "Mirror of \(core.nodeName) · one backup"
        case .canonical(let mirrors): mirrors.count == 1 ? "Its mirror shares this backup" : "\(mirrors.count) mirrors share this backup"
        case .separate: "Backed up on its own"
        }
    }

    /// What the link means, for the inspector.
    var linkDetail: String {
        switch link {
        case .alone:
            return "No other paired node holds this vault."
        case .mirror(let core):
            let pending = onePasswordChecked && canonicalItem == nil
                ? " \(core.nodeName) hasn’t backed it up yet, so \(nodeName)’s keys are in an item of its own until it does." : ""
            return "A mirror of \(core.vaultName) on \(core.nodeName). Its keys are backed up once, in that vault’s 1Password item, with \(nodeName)’s own key checks and attestations, so it restores from there even without \(core.nodeName). Only \(core.nodeName)’s own backups put keys in that item: when \(nodeName) holds a key the item doesn’t have yet, that backup goes to an item of \(nodeName)’s own, recorded in the vault’s item once \(core.nodeName) has backed the key up too. \(nodeName) keeps its own backup approval and its own record of the backup.\(pending)"
        case .canonical(let mirrors):
            return mirrors.count == 1
                ? "This vault’s mirror on another node backs up into the same 1Password item: one item for every copy."
                : "\(mirrors.count) mirrors of this vault on other nodes back up into the same 1Password item: one item for every copy."
        case .separate(let reason):
            return "Another paired node holds a vault with the same id, but its backup stays separate. \(reason)"
        }
    }

    /// An older item that backs up this node's copy on its own, and whether the vault's item covers it.
    func olderItemDetail(_ older: BackupItem) -> String {
        let title = older.title.isEmpty ? older.itemID : older.title
        switch coverage(of: older) {
        case .covered(let canonical):
            return "“\(title)”, an older item for \(nodeName) alone, is covered by “\(canonical.title)”: every key version it holds is there, byte for byte. You can archive it in 1Password once you have checked its notes; Vaulthalla never removes it."
        case .missing(let versions):
            return "“\(title)”, an item for \(nodeName) alone, holds \(Self.versionWords(versions)) the vault’s item doesn’t hold yet. Keep it: it is recorded in the vault’s item once that item holds them, from \(link.core?.nodeName ?? "the vault’s core")’s own backups."
        case .separate(let versions):
            return "“\(title)”, an older item for \(nodeName) alone, is a separate older backup: it holds \(Self.versionWords(versions)), which the vault’s item doesn’t. Keep it; Vaulthalla leaves it as it is."
        case .notRecorded:
            return "“\(title)”, an older item for \(nodeName) alone, is recorded in the vault’s item at the next backup. Keep it until then."
        case .damaged:
            return "“\(title)”, an older item for \(nodeName) alone, looks damaged, so Vaulthalla can’t tell what it covers. Keep it and check it in 1Password; Vaulthalla leaves it as it is."
        }
    }
}
