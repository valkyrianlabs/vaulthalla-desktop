import SwiftUI
import VHCloud
import VHCore
import VHVault

// The Desktop-held vault views of the This Mac space (design/lite-node.md), moved unchanged from the Vaulthalla Cloud
// panes: the previews setting, the vaults in the person's own storage, rename, the person's own key, and a new vault.

/// Where this Mac keeps previews (thumbnails) of a vault's files: on this Mac only (the default) or off, which removes
/// them. A preference of this Mac; the vault and its storage never see it.
struct DesktopVaultPreviewsRow: View {
    var desktop: DesktopVaultsModel
    var uid: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Picker("Previews", selection: .init(get: { desktop.thumbnails(uid) },
                                                set: { choice in Task { await desktop.setThumbnails(uid, choice) } })) {
                Text("This Mac only").tag(DesktopVaultThumbnails.thisMac)
                Text("Off").tag(DesktopVaultThumbnails.off)
            }
            .pickerStyle(.menu)
            .controlSize(.small)
            .fixedSize()
            Text(DesktopVaultsModel.thumbnailsLine)
                .font(.caption).foregroundStyle(.fgSubtle).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct SheetUid: Identifiable {
    let id: String
}

/// Vaults this Mac holds whose storage is in the person's own provider account (they left managed storage), from this
/// Mac's own records: shown whatever the link (unlinked, linking, the cloud unreachable), since they need none. Each
/// says only what is true without the cloud: its name, where its storage is, the bucket, and its state; and takes the
/// person's own key (the same sheet as everywhere).
struct LeftVaultsPanel: View {
    var desktop: DesktopVaultsModel
    @State private var owningKey: String?

    var body: some View {
        Panel(title: "Vaults in your own storage", subtitle: "Their storage is in your own storage provider account. This Mac syncs them with a key you made there.") {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(desktop.leftVaults) { r in
                    let leaving = desktop.leaving(r.uid)
                    let provider = DeviceAccessWording.providerName(leaving?.ejection?.provider)
                    let state = desktop.leftState(r.uid)
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.name).font(.headline)
                            Text("In your own \(provider) account" + (leaving?.ejection?.location.map { ", bucket \u{201C}\($0.bucket)\u{201D}" } ?? ""))
                                .font(.caption).foregroundStyle(.fgSubtle)
                        }
                        Spacer()
                        StatusBadge(label: state.label, tone: tone(state.tone))
                        Button(desktop.needsOwnKey(r.uid) ? "Enter Your Own Key\u{2026}"
                               : leaving?.phase == .ownStorage ? "Use Another Key\u{2026}" : "Use Your Own Key\u{2026}") {
                            owningKey = r.uid
                        }
                        .controlSize(.small)
                        .disabled(leaving == nil)
                    }
                    if let line = desktop.leavingLine(r.uid) {
                        Text(line.text).font(.caption).foregroundStyle(.fgMuted).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .sheet(item: .init(get: { owningKey.map(SheetUid.init) }, set: { owningKey = $0?.id })) { item in
            OwnKeySheet(desktop: desktop, uid: item.id)
        }
    }

    private func tone(_ t: ManagedStorageWording.Tone) -> StatusTone {
        switch t {
        case .ok: .ok
        case .info: .info
        case .warn: .warn
        case .danger: .danger
        case .neutral: .unknown
        }
    }
}

/// Renames a vault this Mac holds: its name here and in Finder, and its sealed label (the name the portal and the
/// account's other installations show), sealed to the account key so Vaulthalla Cloud never reads it.
struct RenameDesktopVaultSheet: View {
    @Environment(\.dismiss) private var dismiss
    var desktop: DesktopVaultsModel
    var uid: String
    @State private var name = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Vault").font(.title2.bold())
            Text("The new name shows here, in Finder, in the portal and on your other devices. It is sealed to your recovery key: Vaulthalla Cloud stores it without being able to read it.")
                .fixedSize(horizontal: false, vertical: true)
            TextField("Vault name", text: $name).textFieldStyle(.roundedBorder)
            if let problem { Text(problem).foregroundStyle(StatusTone.danger.color) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Rename") {
                    Task {
                        problem = await desktop.rename(uid, to: name)
                        if problem == nil { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { name = desktop.name(uid) ?? "" }
    }
}

/// Leaving managed storage: the account holder ejected the account's storage to their own Backblaze account, and this
/// Mac needs a key they make there (Vaulthalla Cloud's short-lived key ends, and it gives no other). The key is checked
/// against the vault's bucket with reads only before anything switches; it is kept in the keychain group shared with the
/// Finder extension and never logged.
struct OwnKeySheet: View {
    @Environment(\.dismiss) private var dismiss
    var desktop: DesktopVaultsModel
    var uid: String
    @State private var keyID = ""
    @State private var secret = ""
    @State private var problem: String?
    @State private var checking = false

    var body: some View {
        let leaving = desktop.leaving(uid)
        let provider = DeviceAccessWording.providerName(leaving?.ejection?.provider)
        let bucket = leaving?.ejection?.location?.bucket
        VStack(alignment: .leading, spacing: 14) {
            Text("Your Own Key for \u{201C}\(desktop.name(uid) ?? "this vault")\u{201D}").font(.title2.bold())
            Text("Your storage moved out of Vaulthalla Cloud: the bucket\(bucket.map { " \u{201C}\($0)\u{201D}" } ?? "") is yours now, in your own \(provider) account. The key this Mac used for it stops working once the move is done, and no other comes, so this Mac needs a key you make there.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("1. Sign in to \(provider) (it emailed you when the account became yours).")
                Text("2. Make an application key that may read and write\(bucket.map { " the bucket \u{201C}\($0)\u{201D}" } ?? " this vault's bucket").")
                Text("3. Enter its key ID and the application key here.")
            }
            .font(.callout).fixedSize(horizontal: false, vertical: true)
            TextField("Key ID", text: $keyID).textFieldStyle(.roundedBorder)
            SecureField("Application key", text: $secret).textFieldStyle(.roundedBorder)
            Text("This Mac only reads the vault's state with the key first, to check it is this vault's bucket; nothing is written until then. The key stays on this Mac, in its keychain.")
                .font(.caption).foregroundStyle(.fgMuted).fixedSize(horizontal: false, vertical: true)
            Text("Until you enter one, the vault stays paused on this Mac. Nothing here or in the bucket is deleted; the bucket stays in your \(provider) account.")
                .font(.caption).foregroundStyle(.fgMuted).fixedSize(horizontal: false, vertical: true)
            if let problem { Text(problem).foregroundStyle(StatusTone.danger.color).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if checking { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) {
                    secret = ""
                    dismiss()
                }
                Button("Check and Use Key") {
                    checking = true
                    let typed = secret
                    Task {
                        problem = await desktop.useOwnKey(uid, keyID: keyID, secret: typed)
                        checking = false
                        if problem == nil {
                            secret = ""
                            dismiss()
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(checking || keyID.trimmingCharacters(in: .whitespaces).isEmpty || secret.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onDisappear { secret = "" }
    }
}

/// "New Vault in Managed Storage": a vault this Mac holds itself, backed by Vaulthalla Cloud's managed storage. Gated
/// on the account (linked, the recovery key held, its offline copy confirmed, a plan with storage); the limits are said
/// here, before anything is made.
struct NewDesktopVaultSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    var desktop: DesktopVaultsModel
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Vault in Managed Storage").font(.title2.bold())
            Text("A vault this Mac holds itself: it encrypts every file and keeps it in your Vaulthalla Cloud storage. Its key is made on this Mac and wrapped to your account's recovery key before anything is stored.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                Text("For now").font(.headline)
                ForEach(DesktopVaultsModel.limits, id: \.self) { line in
                    Label(line, systemImage: "info.circle").font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
            switch desktop.readiness {
            case .ready?:
                TextField("Vault name", text: $name).textFieldStyle(.roundedBorder)
            case .offlineCopyNeeded?, .noAccountKey?:
                Text(desktop.readiness!.sentence).foregroundStyle(StatusTone.warn.color).fixedSize(horizontal: false, vertical: true)
                Button("Go to Recovery Key") {
                    // From the This Mac space too, not only from a Vaulthalla Cloud pane.
                    app.showCloud(.recoveryKey)
                    dismiss()
                }
            case let r?:
                Text(r.sentence).foregroundStyle(StatusTone.warn.color).fixedSize(horizontal: false, vertical: true)
            case nil:
                ProgressView().controlSize(.small)
            }
            if let step = desktop.creating { Text(DesktopVaultsModel.words(step)).font(.callout).foregroundStyle(.fgMuted) }
            if let problem = desktop.problem { Text(problem).foregroundStyle(StatusTone.danger.color) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Create Vault") {
                    Task { if await desktop.create(name: name) { dismiss() } }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(desktop.readiness != .ready || desktop.creating != nil
                          || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480)
        .task { await desktop.refresh() }
    }
}
