import SwiftUI
import VHCloud
import VHVault

/// This Mac ▸ Vaults: the vaults this Mac holds itself (Desktop-held vaults), the local space of design/lite-node.md,
/// apart from the paired servers. Shown only with ``DesktopVaultsFeature`` on (off by default), whatever Vaulthalla
/// Cloud shows: the list is this Mac's own records (step 5), and Vaulthalla Cloud, while its section shows, only adds
/// what it knows about a vault in its managed storage (its storage and this Mac's key). Vaults of the account this Mac
/// doesn't hold stay in Vaulthalla Cloud ▸ Storage.
struct ThisMacVaultsView: View {
    /// Nil while the Vaulthalla Cloud section doesn't show.
    var cloud: CloudModel?
    var desktop: DesktopVaultsModel
    /// AI apps' grants on these vaults; nil only where the app has none to show (previews).
    var aiApps: AIAppsAccessModel?
    @State private var managingRoles = false
    @State private var scroll = ArtScroll()

    /// The picture reacts only to what this Mac can't get done by itself.
    private var art: ArtBackdrop.State { desktop.problem == nil ? .healthy : .warning }

    var body: some View {
        ScrollView {
            ArtHeader(height: 160) {
                SectionHeader(eyebrow: "This Mac", title: "Vaults", subtitle: "Vaults this Mac holds: their keys are made and kept here.") {
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task {
                            await desktop.refresh()
                            if let cloud, cloud.phase == .linked { await cloud.refresh() }
                        }
                    }
                    .controlSize(.small)
                    .disabled(cloud?.busy == true)
                    .onArt()
                    if aiApps != nil {
                        Button("AI App Roles\u{2026}", systemImage: "lock.shield") { managingRoles = true }
                            .controlSize(.small)
                            .onArt()
                            .help("Custom roles for AI apps on this Mac's vaults.")
                    }
                }
            } backdrop: {
                ArtBackdrop(plate: .theCrossing, state: art, scroll: scroll)
            }
            ThisMacVaultsPanel(cloud: cloud, desktop: desktop, aiApps: aiApps)
                .padding([.horizontal, .bottom], Theme.pagePadding)
                .padding(.top, Theme.stackSpacing)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .follows(scroll, height: 160)
        .vaulthallaSheet(isPresented: $managingRoles) {
            if let aiApps { AIAppRolesSheet(access: aiApps) }
        }
        .answersPalette { target in
            guard target == .run(.localRoles) else { return false }
            managingRoles = true
            return true
        }
        .task {
            await desktop.start()
            if let cloud, cloud.phase == .linked, cloud.lastRefresh.map({ Date.now.timeIntervalSince($0) > 30 }) ?? true {
                await cloud.refresh()
            }
        }
    }
}

/// Each vault this Mac holds, from its own record: its name, where its files are stored, its state, and what can be done
/// with it here (Finder, Browse…, Rename…, the previews setting, the person's own key once its storage left managed
/// storage, Stop Holding…), and New Vault.
private struct ThisMacVaultsPanel: View {
    var cloud: CloudModel?
    var desktop: DesktopVaultsModel
    var aiApps: AIAppsAccessModel?
    @State private var aiAppsFor: String?
    @State private var creating = false
    @State private var recovering = false
    @State private var renaming: String?
    @State private var owningKey: String?
    @State private var browsing: String?
    @State private var releasing: String?
    @State private var discarding: String?
    @State private var problem: String?

    var body: some View {
        Panel(title: "Vaults on This Mac", subtitle: "This Mac holds them and their keys; their files are encrypted here before they are stored.") {
            VStack(alignment: .leading, spacing: 12) {
                // First: under the vaults it stands below the fold.
                if let problem = problem ?? desktop.problem {
                    Callout(tone: .danger) { Text(problem).foregroundStyle(.fg) }
                }
                if desktop.held.isEmpty {
                    Text("This Mac holds no vaults yet.").font(.secondaryText).foregroundStyle(.fgSubtle)
                }
                ForEach(desktop.held) { record in
                    if record.id != desktop.held.first?.id { Divider() }
                    VStack(alignment: .leading, spacing: 10) { row(record) }
                        .padding(.vertical, 4)
                }
                if !desktop.held.isEmpty { Divider() }
                HStack {
                    // No Vaulthalla Cloud account needed: the person's own bucket and a recovery kit; managed storage is
                    // one more choice while the cloud section shows.
                    Button("New Vault\u{2026}") { creating = true }
                        .disabled(desktop.creating != nil)
                    Button("Recover a Vault\u{2026}") { recovering = true }
                        .help("A vault kept in your own bucket, from the bucket and its recovery kit.")
                }
            }
        }
        .answersPalette { target in
            switch target {
            case .run(.newLocalVault): creating = true
            case .run(.recoverLocalVault): recovering = true
            case .browseLocal(let uid): browsing = uid
            default: return false
            }
            return true
        }
        .vaulthallaSheet(isPresented: $creating) { NewThisMacVaultSheet(desktop: desktop, cloudShows: cloud != nil) }
        .vaulthallaSheet(isPresented: $recovering) { RecoverVaultSheet(desktop: desktop) }
        .vaulthallaSheet(item: .init(get: { renaming.map(SheetUid.init) }, set: { renaming = $0?.id })) { item in
            RenameDesktopVaultSheet(desktop: desktop, uid: item.id)
        }
        .vaulthallaSheet(item: .init(get: { owningKey.map(SheetUid.init) }, set: { owningKey = $0?.id })) { item in
            OwnKeySheet(desktop: desktop, uid: item.id)
        }
        .vaulthallaSheet(item: .init(get: { browsing.map(SheetUid.init) }, set: { browsing = $0?.id })) { item in
            DesktopVaultBrowser(desktop: desktop, uid: item.id)
        }
        .vaulthallaSheet(item: .init(get: { aiAppsFor.map(SheetUid.init) }, set: { aiAppsFor = $0?.id })) { item in
            if let aiApps {
                VaultAIAppsSheet(access: aiApps, uid: item.id, vaultName: desktop.name(item.id) ?? "this vault")
            }
        }
        #if DEBUG
        .task { openDebugSheet() }
        #endif
        .confirmationDialog("Discard this unfinished vault?", isPresented: .init(get: { discarding != nil }, set: { if !$0 { discarding = nil } }),
                            titleVisibility: .visible, presenting: discarding) { uid in
            Button("Discard", role: .destructive) {
                Task { problem = await desktop.discardUnfinished(uid) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Its creation stopped before anything of it was stored: nothing is in your bucket. This Mac forgets the vault and the key it made for it. The recovery kit saved for it opens nothing; you can delete it.")
        }
        .confirmationDialog("Stop holding this vault on this Mac?", isPresented: .init(get: { releasing != nil }, set: { if !$0 { releasing = nil } }),
                            titleVisibility: .visible, presenting: releasing) { uid in
            Button("Stop Holding", role: .destructive) {
                Task {
                    problem = await desktop.stopHolding(uid)
                    if problem == nil, let cloud, cloud.phase == .linked { await cloud.refresh() }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { uid in
            if desktop.inOwnBucket(uid) {
                Text("This Mac stops syncing it. Your bucket and everything in it stay as they are, and you can recover the vault on any Mac with the bucket and its recovery kit. Your files on this Mac are kept; only the previews made of them are removed.")
            } else {
                Text("Vaulthalla Cloud revokes this Mac's storage key, and the vault waits, held by no device, until you place it on a Mac or a server in the portal. Your files on this Mac are kept; only the previews made of them are removed.")
            }
        }
    }

    #if DEBUG
    private func openDebugSheet() {
        let first = desktop.held.first?.uid
        switch UserDefaults.standard.string(forKey: "VHDebugThisMacSheet") {
        case "new": creating = true
        case "recover": recovering = true
        case "rename": renaming = first
        case "key": owningKey = first
        case "browse": browsing = first
        case "apps", "rules", "role", "roles": aiAppsFor = first
        default: break
        }
    }
    #endif

    @ViewBuilder private func row(_ record: DesktopVaultRecord) -> some View {
        let uid = record.uid
        let left = desktop.hasLeft(uid)
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(record.name).font(.bodyText.weight(.semibold))
                ForEach(storageLines(uid, left: left), id: \.text) { line in
                    Text(line.text).font(.secondaryText).foregroundStyle(tone(line.tone).color)
                }
            }
            Spacer(minLength: 16)
            if left {
                let state = desktop.leftState(uid)
                StatusBadge(label: state.label, tone: tone(state.tone))
            }
            if desktop.discardable(uid) {
                Button("Discard\u{2026}") { discarding = uid }.controlSize(.small)
            } else {
                Toggle("Show in Finder", isOn: .init(get: { desktop.inFinder.contains(uid) },
                                                     set: { on in Task { await desktop.setShownInFinder(uid, on) } }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .fixedSize()
            }
        }
        if let line = left ? desktop.leavingLine(uid)?.text : desktop.sentence(uid) {
            Text(line).font(.secondaryText).foregroundStyle(.fgMuted).fixedSize(horizontal: false, vertical: true)
        }
        if !desktop.discardable(uid) {
            DesktopVaultPreviewsRow(desktop: desktop, uid: uid)
            // Under the vault, not beside its name: they leave it no room in a small window.
            FlowLayout { actions(record, left: left) }
        }
    }

    /// What can be done with a vault this Mac holds.
    @ViewBuilder private func actions(_ record: DesktopVaultRecord, left: Bool) -> some View {
        let uid = record.uid
        Group {
            if desktop.inOwnBucket(uid) {
                Button(desktop.states[uid]?.state == .needsOwnKey(.refused) ? "Enter Your Key\u{2026}" : "Replace Key\u{2026}") {
                    owningKey = uid
                }
                .controlSize(.small)
            } else if desktop.takesOwnKey(uid) {
                Button(desktop.needsOwnKey(uid) ? "Enter Your Own Key\u{2026}"
                       : desktop.leaving(uid)?.phase == .ownStorage ? "Use Another Key\u{2026}" : "Use Your Own Key\u{2026}") {
                    owningKey = uid
                }
                .controlSize(.small)
            }
            Button("Browse\u{2026}") { browsing = uid }
                .controlSize(.small)
                .disabled(!desktop.browsable(uid))
                .help(desktop.browsable(uid)
                      ? "Its folders, files, details and search, from the vault's records on this Mac."
                      : "Finder shows this vault: browse and search it there.")
            Button("Rename\u{2026}") { renaming = uid }.controlSize(.small)
            if aiApps != nil {
                Button("AI Apps\u{2026}") { aiAppsFor = uid }
                    .controlSize(.small)
                    .help("Which AI apps may use this vault through Vaulthalla, and what they may do.")
            }
            if !left {
                Button("Stop Holding\u{2026}") { releasing = uid }.controlSize(.small)
            }
        }
    }

    /// Where the vault's files are stored: in the person's own provider account once they left managed storage (from this
    /// Mac's own record); otherwise Vaulthalla Cloud managed storage, with the cloud's word on its storage and this Mac's
    /// key when the cloud section shows and lists it.
    private func storageLines(_ uid: String, left: Bool) -> [(text: String, tone: ManagedStorageWording.Tone)] {
        if desktop.inOwnBucket(uid) {
            return [(desktop.ownStorageLine(uid), .neutral), (desktop.recoveryLine(uid), .neutral)]
        }
        if left {
            let leaving = desktop.leaving(uid)
            let provider = DeviceAccessWording.providerName(leaving?.ejection?.provider)
            let bucket = leaving?.ejection?.location.map { ", bucket \u{201C}\($0.bucket)\u{201D}" } ?? ""
            return [("In your own \(provider) account" + bucket, .neutral)]
        }
        var lines: [(text: String, tone: ManagedStorageWording.Tone)] = [("In Vaulthalla Cloud managed storage", .neutral)]
        if let v = cloud?.storage?.vault(uid), v.movedTo == nil {
            for line in [DeviceAccessWording.bucket(v), DeviceAccessWording.key(v.credential, now: .now, mine: true)] {
                lines.append((line.text, line.tone))
            }
        }
        return lines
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
