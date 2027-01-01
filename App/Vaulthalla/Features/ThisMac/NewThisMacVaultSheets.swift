import SwiftUI
import UniformTypeIdentifiers
import VHCore
import VHRecovery
import VHVault

// Creating a vault on This Mac with no Vaulthalla Cloud account, and recovering one from its kit (design/lite-node.md,
// step 6): the person's own bucket, checked before it is used, and a per-vault recovery kit confirmed saved (1Password
// when it is set up, else a file the person keeps) before anything is stored.

/// New Vault…: where the vault is stored (the person's own bucket; Vaulthalla Cloud managed storage too when this Mac
/// has it), how it can be recovered, and what losing both this Mac and the kit means.
struct NewThisMacVaultSheet: View {
    @Environment(\.dismiss) private var dismiss
    var desktop: DesktopVaultsModel
    /// Vaulthalla Cloud's section shows: managed storage is offered too.
    var cloudShows: Bool

    enum Storage: Hashable { case ownBucket, managed }
    @State private var storage = Storage.ownBucket

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Vault").font(.groupTitle)
            Text("A vault this Mac holds itself: its key is made here, and every file is encrypted here before it is stored.")
                .fixedSize(horizontal: false, vertical: true)
            if cloudShows && desktop.offersManagedStorage {
                Picker("Stored in", selection: $storage) {
                    Text("Your own bucket").tag(Storage.ownBucket)
                    Text("Vaulthalla Cloud managed storage").tag(Storage.managed)
                }
                .pickerStyle(.segmented)
            }
            switch storage {
            case .ownBucket: OwnBucketVaultForm(desktop: desktop) { dismiss() }
            case .managed: ManagedVaultForm(desktop: desktop) { dismiss() }
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

/// A bucket of the person's own: its S3 address, region and name, and a key they made for it there.
struct OwnBucketFields: View {
    @Binding var endpoint: String
    @Binding var region: String
    @Binding var bucket: String
    @Binding var keyID: String
    @Binding var secret: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("S3 address, e.g. https://s3.us-west-004.backblazeb2.com", text: $endpoint).textFieldStyle(.roundedBorder)
            HStack {
                TextField("Region, e.g. us-west-004", text: $region).textFieldStyle(.roundedBorder)
                TextField("Bucket name", text: $bucket).textFieldStyle(.roundedBorder)
            }
            HStack {
                TextField("Key ID", text: $keyID).textFieldStyle(.roundedBorder)
                SecureField("Application key", text: $secret).textFieldStyle(.roundedBorder)
            }
        }
    }

    var filled: Bool {
        ![endpoint, region, bucket, keyID, secret].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    func value() -> OwnBucket {
        OwnBucket(endpoint: endpoint, region: region, bucket: bucket, keyID: keyID, secret: SecretBytes(Data(secret.utf8)))
    }
}

/// The recovery kit as the file the person saves (JSON, the `vh.recovery-kit` document).
struct RecoveryKitFile: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    let document: SecretBytes

    init(document: SecretBytes) { self.document = document }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        document = SecretBytes(data)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: document.withUnsafeBytes { Data($0) })
    }
}

/// The person's own bucket and a recovery kit: the bucket checked (empty, never overwriting what a vault stores), the
/// kit saved and confirmed by reading it back, then the vault created. Nothing of the vault is stored before both.
struct OwnBucketVaultForm: View {
    var desktop: DesktopVaultsModel
    var done: () -> Void

    @State private var draft: DesktopVaultsModel.OwnDraft?
    @State private var name = ""
    @State private var endpoint = ""
    @State private var region = ""
    @State private var bucket = ""
    @State private var keyID = ""
    @State private var secret = ""
    @State private var bucketChecked = false
    @State private var checking = false
    @State private var onePassword = false
    @State private var document: SecretBytes?
    @State private var savingToOnePassword = false
    @State private var exporting = false
    @State private var kitPlace: DesktopVaultKitPlace?
    @State private var kitFileName: String?
    /// The kit file is on this Mac's own disk: lost with this Mac unless that folder is synced or backed up elsewhere.
    @State private var kitOnThisMac = false
    /// The person acknowledged that (required before Create Vault).
    @State private var kitOnThisMacAcknowledged = false
    @State private var problem: String?
    @State private var creating = false

    private var fields: OwnBucketFields {
        OwnBucketFields(endpoint: $endpoint, region: $region, bucket: $bucket, keyID: $keyID, secret: $secret)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Vault name", text: $name).textFieldStyle(.roundedBorder)

            SheetScroll(spacing: 12) {
                Text("1. Where it is stored").font(.bodyText.weight(.semibold))
                Text("A bucket of your own at an S3-compatible provider, empty and with versioning on, and a key that may read and write it. This Mac checks the provider never lets anything overwrite what a vault stores; it writes a few test objects and deletes them.")
                    .font(.bodyText).fixedSize(horizontal: false, vertical: true)
                fields.disabled(bucketChecked)
                HStack {
                    if bucketChecked {
                        Label("Bucket checked", systemImage: "checkmark.circle.fill").foregroundStyle(StatusTone.ok.color)
                        Button("Change") { bucketChecked = false }.controlSize(.small)
                    } else {
                        Button("Check Bucket") { checkBucket() }
                            .disabled(checking || !fields.filled)
                        if checking { ProgressView().controlSize(.small) }
                    }
                }

                Text("2. How it can be recovered").font(.bodyText.weight(.semibold))
                Text("With its recovery kit: a small document you keep. With the kit and your bucket, Vaulthalla recovers the vault on any Mac, even if this one is gone. Anyone with both can read the vault.")
                    .font(.bodyText).fixedSize(horizontal: false, vertical: true)
                kitStep

                VStack(alignment: .leading, spacing: 4) {
                    ForEach(DesktopVaultsModel.ownLimits, id: \.self) { line in
                        Label(line, systemImage: "info.circle").font(.secondaryText).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let step = desktop.creating, creating { Text(DesktopVaultsModel.words(step)).font(.secondaryText).foregroundStyle(.fgMuted) }
                if let problem = problem ?? (creating ? nil : desktop.problem) {
                    Text(problem).toned(.danger).fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Create Vault") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(creating || !bucketChecked || kitPlace == nil || (kitOnThisMac && !kitOnThisMacAcknowledged)
                              || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .task {
            if draft == nil { draft = desktop.startOwnVault() }
            onePassword = await desktop.kitKeeperAvailable()
        }
        .fileExporter(isPresented: $exporting, document: document.map(RecoveryKitFile.init(document:)),
                      contentType: .json, defaultFilename: "Vaulthalla recovery kit - \(trimmedName)") { result in
            switch result {
            case .success(let url): confirmFile(url)
            case .failure(let error): problem = "The kit wasn't saved: \(error.localizedDescription)"
            }
        }
        .onDisappear {
            // Every way out of the flow (Cancel, the other storage chosen, the sheet closed, a vault created) forgets the
            // kit's seed and the bucket's key.
            if let draft { desktop.endOwnVault(draft) }
            document = nil
            secret = ""
        }
    }

    private var trimmedName: String {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "vault" : t
    }

    @ViewBuilder private var kitStep: some View {
        if let kitPlace {
            Label(kitPlace == .onePassword ? "Saved in 1Password, read back and checked: it opens this vault."
                  : "Saved as \u{201C}\(kitFileName ?? "your kit")\u{201D}, read back and checked: it opens this vault. The file isn't encrypted: keep it like a password.",
                  systemImage: "checkmark.circle.fill")
                .foregroundStyle(StatusTone.ok.color).fixedSize(horizontal: false, vertical: true)
            if kitPlace == .file && kitOnThisMac {
                VStack(alignment: .leading, spacing: 6) {
                    Label("This copy is on this Mac's own disk. If this Mac is lost, this copy is lost with it, unless that folder is synced or backed up somewhere else.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(StatusTone.warn.color).fixedSize(horizontal: false, vertical: true)
                    Toggle("I've copied the kit off this Mac, or that folder is synced or backed up somewhere else", isOn: $kitOnThisMacAcknowledged)
                        .toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            HStack {
                if onePassword {
                    Button("Save Kit to 1Password") { saveToOnePassword() }
                        .disabled(savingToOnePassword || name.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Save as a File Instead\u{2026}") { exportFile() }
                        .disabled(savingToOnePassword || name.trimmingCharacters(in: .whitespaces).isEmpty)
                } else {
                    Button("Save Kit File\u{2026}") { exportFile() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if savingToOnePassword { ProgressView().controlSize(.small) }
            }
            Text(onePassword
                 ? "1Password is set up on this Mac, so the kit can go there as its own item: one less thing to keep. Or save it as a file and keep that yourself."
                 : "Save it somewhere that outlives this Mac: a USB drive, or a folder that is synced or backed up elsewhere (you can print it too). The file isn't encrypted: anyone with it and your bucket can read the vault, so keep it like a password. This Mac reads it back from where you saved it to check it before the vault is made.")
                .font(.secondaryText).foregroundStyle(.fgSubtle).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func kitDocument() -> SecretBytes? {
        guard let draft else { return nil }
        if let document { return document }
        let made = desktop.kitDocument(draft)
        document = made
        return made
    }

    private func checkBucket() {
        guard let draft else { return }
        checking = true
        problem = nil
        let value = fields.value()
        Task {
            problem = await desktop.checkBucket(value, for: draft)
            bucketChecked = problem == nil
            checking = false
        }
    }

    private func saveToOnePassword() {
        guard let draft, let kit = kitDocument() else { return }
        savingToOnePassword = true
        problem = nil
        Task {
            if let failed = await desktop.saveKitToOnePassword(kit, draft: draft, name: trimmedName) {
                problem = failed + " You can save the kit as a file instead."
            } else {
                kitPlace = .onePassword
            }
            savingToOnePassword = false
        }
    }

    private func exportFile() {
        guard kitDocument() != nil else { return }
        problem = nil
        exporting = true
    }

    private func confirmFile(_ url: URL) {
        guard let draft else { return }
        switch desktop.confirmKitFile(url, draft: draft) {
        case .refused(let failed):
            problem = failed
        case .confirmed(let onThisMac):
            kitPlace = .file
            kitFileName = url.lastPathComponent
            kitOnThisMac = onThisMac
            kitOnThisMacAcknowledged = false
        }
    }

    private func create() {
        guard let draft else { return }
        creating = true
        problem = nil
        Task {
            if await desktop.createOwn(draft, name: name) {
                document = nil
                secret = ""
                done()
            }
            creating = false
        }
    }

    private func cancel() {
        if let draft { desktop.endOwnVault(draft) }
        document = nil
        secret = ""
        done()
    }
}

/// Recover a Vault…: a vault made in the person's own bucket comes back on this Mac from the bucket and its recovery kit
/// (a file they kept, or 1Password). Nothing of the Mac that made it is needed; this Mac takes the vault over.
struct RecoverVaultSheet: View {
    @Environment(\.dismiss) private var dismiss
    var desktop: DesktopVaultsModel

    @State private var name = ""
    @State private var endpoint = ""
    @State private var region = ""
    @State private var bucket = ""
    @State private var keyID = ""
    @State private var secret = ""
    @State private var kit: SecretBytes?
    @State private var kitSource: DesktopVaultKitPlace?
    @State private var kitLabel: String?
    @State private var importing = false
    @State private var onePassword = false
    @State private var onePasswordKits: [RecoveryKitListing]?
    @State private var problem: String?
    @State private var working = false

    private var fields: OwnBucketFields {
        OwnBucketFields(endpoint: $endpoint, region: $region, bucket: $bucket, keyID: $keyID, secret: $secret)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recover a Vault").font(.groupTitle)
            Text("A vault kept in your own bucket comes back on this Mac from the bucket and its recovery kit, even if the Mac that made it is gone. This Mac then holds it and writes to it.")
                .fixedSize(horizontal: false, vertical: true)
            SheetScroll(spacing: 12) {
                Text("The recovery kit").font(.bodyText.weight(.semibold))
                if let kitLabel {
                    Label(kitLabel, systemImage: "doc.text").fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Choose Kit File\u{2026}") { importing = true }
                    if onePassword {
                        Button("From 1Password\u{2026}") { loadOnePasswordKits() }.disabled(working)
                    }
                }
                if let kits = onePasswordKits {
                    if kits.isEmpty {
                        Text("1Password holds no recovery kit of Vaulthalla.").font(.secondaryText).foregroundStyle(.fgSubtle)
                    }
                    ForEach(kits) { listing in
                        Button("\(listing.vaultName)\(listing.savedAt.map { " (saved \($0))" } ?? "")") { readOnePasswordKit(listing) }
                            .buttonStyle(.link)
                    }
                }
                Text("Its bucket").font(.bodyText.weight(.semibold))
                fields
                TextField("Name on this Mac (optional)", text: $name).textFieldStyle(.roundedBorder)
                if let problem { Text(problem).toned(.danger).fixedSize(horizontal: false, vertical: true) }
            }

            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { close() }
                    .keyboardShortcut(.cancelAction)
                Button("Recover Vault") { recover() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(working || kit == nil || !fields.filled)
            }
        }
        .padding(20)
        .frame(width: 560)
        .task { onePassword = await desktop.kitKeeperAvailable() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .data]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard var data = try? Data(contentsOf: url) else {
                problem = "That file couldn't be read."
                return
            }
            kit = SecretBytes(data)
            data.resetBytes(in: 0 ..< data.count)
            kitSource = .file
            kitLabel = "The kit \u{201C}\(url.lastPathComponent)\u{201D}"
            problem = nil
        }
        .onDisappear {
            kit = nil
            secret = ""
        }
    }

    private func loadOnePasswordKits() {
        working = true
        Task {
            do {
                onePasswordKits = try await desktop.onePasswordKits()
                problem = nil
            } catch {
                problem = "1Password didn't list its kits: \(error.localizedDescription)"
            }
            working = false
        }
    }

    private func readOnePasswordKit(_ listing: RecoveryKitListing) {
        working = true
        Task {
            do {
                kit = try await desktop.readOnePasswordKit(listing)
                kitSource = .onePassword
                kitLabel = "The kit of \u{201C}\(listing.vaultName)\u{201D} from 1Password"
                if name.isEmpty { name = listing.vaultName }
                problem = nil
            } catch {
                problem = "1Password didn't give the kit: \(error.localizedDescription)"
            }
            working = false
        }
    }

    private func recover() {
        guard let kit, let kitSource else { return }
        working = true
        problem = nil
        let value = fields.value()
        Task {
            problem = await desktop.recover(kit, from: kitSource, bucket: value, name: name)
            working = false
            if problem == nil { close() }
        }
    }

    private func close() {
        kit = nil
        secret = ""
        dismiss()
    }
}
