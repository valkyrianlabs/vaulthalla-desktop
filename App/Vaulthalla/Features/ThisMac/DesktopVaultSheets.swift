import SwiftUI
import VHCloud
import VHCore
import VHVault

// The Desktop-held vault views of the This Mac space (design/lite-node.md), moved from the Vaulthalla Cloud panes: the
// previews setting, rename, the person's own key, and a new vault.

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
                .font(.secondaryText).foregroundStyle(.fgSubtle).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct SheetUid: Identifiable {
    let id: String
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
            Text("Rename Vault").font(.groupTitle)
            Text("The new name shows here, in Finder, in the portal and on your other devices. It is sealed to your recovery key: Vaulthalla Cloud stores it without being able to read it.")
                .fixedSize(horizontal: false, vertical: true)
            TextField("Vault name", text: $name).textFieldStyle(.roundedBorder)
            if let problem { Text(problem).toned(.danger) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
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
        if desktop.inOwnBucket(uid) { ownBucketBody } else { ejectedBody }
    }

    /// A vault in the person's own bucket: its key was refused, or they replace it.
    private var ownBucketBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("A Key for \u{201C}\(desktop.name(uid) ?? "this vault")\u{201D}").font(.groupTitle)
            Text("\(desktop.ownStorageLine(uid)). Make an application key there that may read and write this bucket, and enter it here.")
                .fixedSize(horizontal: false, vertical: true)
            TextField("Key ID", text: $keyID).textFieldStyle(.roundedBorder)
            SecureField("Application key", text: $secret).textFieldStyle(.roundedBorder)
            Text("This Mac only reads the vault's state with the key first, to check it is this vault's bucket; nothing is written until then. The key stays on this Mac, in its keychain. Until a key works, the vault stays paused here; nothing here or in the bucket is deleted.")
                .font(.secondaryText).foregroundStyle(.fgMuted).fixedSize(horizontal: false, vertical: true)
            footer
        }
        .padding(20)
        .frame(width: 520)
        .onDisappear { secret = "" }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let problem { Text(problem).toned(.danger).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if checking { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) {
                    secret = ""
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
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
    }

    @ViewBuilder private var ejectedBody: some View {
        let leaving = desktop.leaving(uid)
        let provider = DeviceAccessWording.providerName(leaving?.ejection?.provider)
        let bucket = leaving?.ejection?.location?.bucket
        VStack(alignment: .leading, spacing: 14) {
            Text("Your Own Key for \u{201C}\(desktop.name(uid) ?? "this vault")\u{201D}").font(.groupTitle)
            Text("Your storage moved out of Vaulthalla Cloud: the bucket\(bucket.map { " \u{201C}\($0)\u{201D}" } ?? "") is yours now, in your own \(provider) account. The key this Mac used for it stops working once the move is done, and no other comes, so this Mac needs a key you make there.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("1. Sign in to \(provider) (it emailed you when the account became yours).")
                Text("2. Make an application key that may read and write\(bucket.map { " the bucket \u{201C}\($0)\u{201D}" } ?? " this vault's bucket").")
                Text("3. Enter its key ID and the application key here.")
            }
            .font(.bodyText).fixedSize(horizontal: false, vertical: true)
            TextField("Key ID", text: $keyID).textFieldStyle(.roundedBorder)
            SecureField("Application key", text: $secret).textFieldStyle(.roundedBorder)
            Text("This Mac only reads the vault's state with the key first, to check it is this vault's bucket; nothing is written until then. The key stays on this Mac, in its keychain.")
                .font(.secondaryText).foregroundStyle(.fgMuted).fixedSize(horizontal: false, vertical: true)
            Text("Until you enter one, the vault stays paused on this Mac. Nothing here or in the bucket is deleted; the bucket stays in your \(provider) account.")
                .font(.secondaryText).foregroundStyle(.fgMuted).fixedSize(horizontal: false, vertical: true)
            footer
        }
        .padding(20)
        .frame(width: 520)
        .onDisappear { secret = "" }
    }
}

/// Managed storage as one choice of "New Vault…": a vault this Mac holds itself, backed by Vaulthalla Cloud's managed
/// storage. Gated on the account (linked, the recovery key held, its offline copy confirmed, a plan with storage); the
/// limits are said here, before anything is made.
struct ManagedVaultForm: View {
    @Environment(AppModel.self) private var app
    var desktop: DesktopVaultsModel
    var done: () -> Void
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("It encrypts every file and keeps it in your Vaulthalla Cloud storage. Its key is made on this Mac and wrapped to your account's recovery key before anything is stored.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                Text("For now").font(.bodyText.weight(.semibold))
                ForEach(DesktopVaultsModel.limits, id: \.self) { line in
                    Label(line, systemImage: "info.circle").font(.bodyText).fixedSize(horizontal: false, vertical: true)
                }
            }
            switch desktop.readiness {
            case .ready?:
                TextField("Vault name", text: $name).textFieldStyle(.roundedBorder)
            case .offlineCopyNeeded?, .noAccountKey?:
                Text(desktop.readiness!.sentence).toned(.warn).fixedSize(horizontal: false, vertical: true)
                Button("Go to Recovery Key") {
                    // From the This Mac space too, not only from a Vaulthalla Cloud pane.
                    app.showCloud(.recoveryKey)
                    done()
                }
            case let r?:
                Text(r.sentence).toned(.warn).fixedSize(horizontal: false, vertical: true)
            case nil:
                ProgressView().controlSize(.small)
            }
            if let step = desktop.creating { Text(DesktopVaultsModel.words(step)).font(.secondaryText).foregroundStyle(.fgMuted) }
            if let problem = desktop.problem { Text(problem).toned(.danger) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { done() }
                    .keyboardShortcut(.cancelAction)
                Button("Create Vault") {
                    Task { if await desktop.create(name: name) { done() } }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(desktop.readiness != .ready || desktop.creating != nil
                          || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .task { await desktop.refresh() }
    }
}
