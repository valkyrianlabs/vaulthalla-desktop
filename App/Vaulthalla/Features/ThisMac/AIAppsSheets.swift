import SwiftUI
import VHCore
import VHVaultAccess

// AI apps on this Mac's vaults (design/lite-node.md, "Access: one owner"): per vault, which AI app may do what through
// Vaulthalla; the owner's custom roles; each grant's folder rules. The role editor and the folder rules are the shared
// ones the Servers space uses (Features/RoleEditing).

/// What the page says about how AI apps reach this Mac's vaults, and the two limits of what a grant does.
enum AIAppsWording {
    static let howTitle = "How AI apps reach this vault"
    static let how = "An AI app with access sees This Mac as one of its Vaulthalla nodes and works here with the role you give it. Vaulthalla must be open; while it is locked with AI apps paused, they can do nothing here."
    static let finderLimit = "A vault shown in Finder is files on this Mac: an app that macOS lets into that folder can read them without asking Vaulthalla."
    static let bridgeLimit = "Vaulthalla knows which AI app it serves from how that app started Vaulthalla's bridge, so another program you run could start it under another app's name. These choices limit what AI apps can do through Vaulthalla; they don't put a wall around programs running as you."
}

/// The AI apps of one vault this Mac holds: each app's access (none, a basic role or a custom one), on or off, its
/// folder rules, and what that lets it do, in words. You, the owner, always have full access.
struct VaultAIAppsSheet: View {
    @Environment(\.dismiss) private var dismiss
    var access: AIAppsAccessModel
    var uid: String
    var vaultName: String

    @State private var problem: String?
    @State private var rulesFor: AgentClient?
    @State private var newRoleFor: AgentClient?
    @State private var managingRoles = false
    @State private var startingOver = false

    /// What the role picker can choose.
    enum Choice: Hashable {
        case none
        case role(AccessRoleRef)
        case newCustom
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetTitle(title: "AI Apps in \u{201C}\(vaultName)\u{201D}", systemImage: "sparkles",
                       subtitle: "What each AI app may do in this vault through Vaulthalla. You always have full access.")
            Callout(tone: .info, systemImage: "sparkles") {
                Text(AIAppsWording.howTitle).fontWeight(.semibold)
                Text(AIAppsWording.how).foregroundStyle(.fgMuted)
            }
            if let refusal = access.problem {
                Callout(tone: .danger) {
                    Text(refusal)
                    if access.isDamaged {
                        Button("Start Over\u{2026}") { startingOver = true }.controlSize(.small)
                    }
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(access.apps) { client in
                        appRow(client)
                    }
                }
            }
            .frame(minHeight: 120)
            VStack(alignment: .leading, spacing: 6) {
                Label(AIAppsWording.finderLimit, systemImage: "folder")
                Label(AIAppsWording.bridgeLimit, systemImage: "person.badge.shield.checkmark")
            }
            .font(.secondaryText)
            .foregroundStyle(.fgSubtle)
            .fixedSize(horizontal: false, vertical: true)
            if let problem {
                Text(problem).font(.bodyText).toned(.danger).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Custom Roles\u{2026}") { managingRoles = true }
                    .disabled(access.state.book == nil)
                if access.checkingBridges { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .sheetFrame(width: 620, height: 680)
        .task {
            access.reload()
            #if DEBUG
            switch UserDefaults.standard.string(forKey: "VHDebugThisMacSheet") {
            case "rules": rulesFor = .claudeCode
            case "role": newRoleFor = .claudeCode
            case "roles": managingRoles = true
            default: break
            }
            #endif
            await access.refreshBridges()
        }
        .vaulthallaSheet(item: $rulesFor) { client in
            AIAppFolderRulesSheet(access: access, client: client, uid: uid, vaultName: vaultName)
        }
        .vaulthallaSheet(item: $newRoleFor) { client in
            AIAppRoleEditorSheet(access: access, editing: nil) { id in
                problem = access.setRole(.custom(id), for: client, on: uid)
            }
        }
        .vaulthallaSheet(isPresented: $managingRoles) { AIAppRolesSheet(access: access) }
        .confirmationDialog("Start over with no AI app access?", isPresented: $startingOver, titleVisibility: .visible) {
            Button("Start Over", role: .destructive) { problem = access.discardDamaged() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("What was saved can't be read, so it is removed: every AI app loses access to every vault on this Mac, and your custom roles are gone. You can give access again afterwards.")
        }
    }

    @ViewBuilder private func appRow(_ client: AgentClient) -> some View {
        let grant = access.grant(client, uid)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(client.displayName).font(.bodyText.weight(.semibold))
                bridgePill(client)
                Spacer()
                if let grant {
                    rolePicker(client, grant: grant)
                    Toggle("On", isOn: .init(get: { grant.enabled },
                                             set: { problem = access.setEnabled($0, for: client, on: uid) }))
                        .toggleStyle(.switch).controlSize(.small).labelsHidden()
                        .help(grant.enabled ? "Turn this app's access off, keeping its role and folder rules"
                                            : "Turn this app's access back on")
                } else {
                    Text("No access").font(.secondaryText).foregroundStyle(.fgSubtle)
                    Button("Give Access") { problem = access.setRole(.default, for: client, on: uid) }
                        .controlSize(.small)
                        .disabled(access.state.book == nil)
                        .help("Starts at Reader: it can list, preview, read and copy, and change nothing. You can pick another role after.")
                }
            }
            if let grant {
                ForEach(access.summary(grant), id: \.self) { line in
                    Text(line).font(.secondaryText).foregroundStyle(.fgMuted).fixedSize(horizontal: false, vertical: true)
                }
                Button(grant.overrides.isEmpty ? "Folder Rules\u{2026}" : "Folder Rules (\(grant.overrides.count))\u{2026}") {
                    rulesFor = client
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .panelSurface(radius: Theme.radiusCard)
    }

    private func rolePicker(_ client: AgentClient, grant: AccessGrant) -> some View {
        Picker("Role", selection: .init(get: { Choice.role(grant.role) }, set: { choice in
            switch choice {
            case .none: problem = access.setRole(nil, for: client, on: uid)
            case .role(let ref): problem = access.setRole(ref, for: client, on: uid)
            case .newCustom: newRoleFor = client
            }
        })) {
            Text("None").tag(Choice.none)
            Divider()
            ForEach(access.basicRoles) { role in
                Text(role.name).tag(Choice.role(role.ref))
            }
            if !access.customRoles.isEmpty {
                Divider()
                ForEach(access.customRoles) { role in
                    Text(role.name).tag(Choice.role(role.ref))
                }
            }
            if access.role(grant.role) == nil {
                Text(access.roleName(grant.role)).tag(Choice.role(grant.role))
            }
            Divider()
            Text("New Custom Role\u{2026}").tag(Choice.newCustom)
        }
        .labelsHidden()
        .fixedSize()
        .controlSize(.small)
    }

    @ViewBuilder private func bridgePill(_ client: AgentClient) -> some View {
        switch access.bridges[client] ?? .unknown {
        case .added: Pill(text: "Bridge added", accent: true, help: "Vaulthalla's bridge is added to \(client.displayName).")
        case .notAdded: Pill(text: "Bridge not added", help: "Add it in Settings \u{25B8} Agents. Until then \(client.displayName) can't use Vaulthalla at all.")
        case .unknown: Pill(text: access.checkingBridges ? "Checking\u{2026}" : "Bridge not checked")
        }
    }
}

/// One grant's folder rules: a file or folder permission allowed or denied where a pattern matches, whatever the role
/// says. The shared override editor; patterns are checked by vl-rbac.
struct AIAppFolderRulesSheet: View {
    @Environment(\.dismiss) private var dismiss
    var access: AIAppsAccessModel
    var client: AgentClient
    var uid: String
    var vaultName: String

    @State private var permission = ""
    @State private var effect = PathOverride.Effect.deny.rawValue
    @State private var pattern = "/"
    @State private var problem: String?
    @State private var removing: PathOverride?

    private var overrides: [PathOverride] { access.grant(client, uid)?.overrides ?? [] }

    var body: some View {
        let grant = access.grant(client, uid)
        VStack(alignment: .leading, spacing: 16) {
            SheetTitle(title: "Folder Rules for \(client.displayName)", systemImage: "slider.horizontal.3",
                       subtitle: "On top of its role, \u{201C}\(grant.map { access.roleName($0.role) } ?? "none")\u{201D}, in \(vaultName). A matching rule wins over the role.")
            SheetScroll(spacing: 16) {
                if grant == nil {
                    Text("\(client.displayName) has no access to this vault, so there is nothing to limit.")
                        .font(.secondaryText).foregroundStyle(.fgSubtle)
                } else {
                    PathOverrideList(
                        items: overrides.map { rule in
                            PathOverrideItem(id: rule.id, permission: rule.permission,
                                             help: access.permissions.first { $0.qualified == rule.permission }?.description ?? "",
                                             glob: rule.glob, effect: rule.effect.rawValue, enabled: rule.enabled)
                        },
                        busy: false,
                        setEffect: { item, value in
                            change(item) { $0.effect = PathOverride.Effect(rawValue: value) ?? $0.effect }
                        },
                        setEnabled: { item, on in change(item) { $0.enabled = on } },
                        remove: { item in removing = overrides.first { $0.id == item.id } })
                    PathOverrideAddForm(
                        permissions: access.permissions, permission: $permission, effect: $effect, pattern: $pattern,
                        patternProblem: access.patternProblem(pattern), busy: false, add: add
                    ) {
                        if let problem {
                            Text(problem).font(.bodyText).toned(.danger)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 600)
        .confirmationDialog("Remove this rule?", isPresented: .init(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { rule in
            Button("Remove Rule", role: .destructive) {
                problem = access.setOverrides(overrides.filter { $0.id != rule.id }, for: client, on: uid)
            }
            Button("Cancel", role: .cancel) {}
        } message: { rule in
            Text("\(PermissionCatalog.longLabel(.vault, rule.permission)) in \(rule.glob) goes back to what the role allows.")
        }
    }

    private func change(_ item: PathOverrideItem, _ edit: (inout PathOverride) -> Void) {
        var next = overrides
        guard let index = next.firstIndex(where: { $0.id == item.id }) else { return }
        edit(&next[index])
        problem = access.setOverrides(next, for: client, on: uid)
    }

    private func add() {
        let rule = PathOverride(permission: permission, glob: pattern.trimmingCharacters(in: .whitespaces),
                                effect: PathOverride.Effect(rawValue: effect) ?? .deny)
        var next = overrides
        if let index = next.firstIndex(where: { $0.id == rule.id }) { next[index] = rule } else { next.append(rule) }
        problem = access.setOverrides(next, for: client, on: uid)
        if problem == nil {
            permission = ""
            pattern = "/"
        }
    }
}

/// Creates a custom role (from any role, or nothing) or edits one: its name, description and every permission an AI
/// app can hold here, in the shared role editor. Saving an edit changes every grant that uses the role.
struct AIAppRoleEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    var access: AIAppsAccessModel
    /// Nil: a new role.
    var editing: UUID?
    var onSaved: (UUID) -> Void = { _ in }

    @State private var name = ""
    @State private var summary = ""
    @State private var values: [String: Bool] = [:]
    @State private var saved: [String: Bool] = [:]
    @State private var start: AccessRoleRef?
    @State private var problem: String?
    @State private var loaded = false

    private var creating: Bool { editing == nil }
    private var changed: Set<String> {
        Set(access.permissions.map(\.qualified).filter { (values[$0] ?? false) != (saved[$0] ?? false) })
    }
    private var uses: Int { editing.map { access.uses(.custom($0)) } ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                SheetTitle(title: creating ? "New AI App Role" : (access.role(.custom(editing!))?.name ?? "Role"),
                           systemImage: "lock.shield",
                           subtitle: "What an AI app with this role can do inside a vault on this Mac. Only file and folder permissions are offered: an app never manages access, sync or sharing here.")
                if !creating {
                    Callout(tone: .info, systemImage: "info.circle") {
                        Text(uses == 0 ? "No AI app uses this role yet."
                                       : "Saving changes \(AccessFormat.count(uses, "grant")) that use this role.")
                            .foregroundStyle(.fgMuted)
                    }
                }
            }
            .padding([.horizontal, .top], 22)
            .padding(.bottom, 14)

            RoleDetailsFields<AccessRoleRef>(
                name: $name, summary: $summary, editable: true, namePrompt: "e.g. Drafts writer",
                startFrom: creating
                    ? RoleDetailsFields<AccessRoleRef>.StartFrom(
                        selection: $start, noneLabel: "Nothing granted",
                        options: access.roles.map { RoleDetailsFields<AccessRoleRef>.Option(id: $0.ref, label: $0.name) })
                    : nil)
                .onChange(of: start) { _, ref in apply(ref) }
                .padding(.horizontal, 22)
                .padding(.bottom, 14)

            Divider().opacity(0.5)

            PermissionMatrix(kind: .vault, permissions: access.permissions, values: $values, readOnly: false, locked: nil,
                             changed: creating ? [] : changed,
                             emptyCatalog: "The permission rules listed no permissions, so nothing can be granted.")

            Divider().opacity(0.5)

            VStack(alignment: .leading, spacing: 10) {
                if let problem {
                    Callout(tone: .danger) { Text(problem) }
                }
                HStack(spacing: 10) {
                    Text(creating ? "\(values.values.filter { $0 }.count) permissions granted"
                                  : (changed.isEmpty ? "No unsaved permission changes" : AccessFormat.count(changed.count, "unsaved change")))
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                        .monospacedDigit()
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button(creating ? "Create Role" : "Save") { save() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(access.state.book == nil)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .sheetFrame(width: 820, height: 720)
        .onAppear(perform: load)
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        var initial = Dictionary(uniqueKeysWithValues: access.permissions.map { ($0.qualified, false) })
        if let editing, let role = access.role(.custom(editing)) {
            name = role.name
            summary = role.description
            for qualified in role.granted { initial[qualified] = true }
        }
        values = initial
        saved = initial
    }

    private func apply(_ ref: AccessRoleRef?) {
        let granted = ref.flatMap { access.role($0)?.granted } ?? []
        values = Dictionary(uniqueKeysWithValues: access.permissions.map { ($0.qualified, granted.contains($0.qualified)) })
    }

    private func save() {
        problem = nil
        let granted = Set(values.filter(\.value).map(\.key))
        switch access.saveRole(id: editing, name: name, description: summary, granted: granted) {
        case .success(let id):
            onSaved(id)
            dismiss()
        case .failure(let error):
            problem = error.description
        }
    }
}

/// The owner's custom roles: each with how many grants use it, edit, delete, and a new one. Deleting one in use asks
/// where its grants go; it never moves them to another role on its own.
struct AIAppRolesSheet: View {
    @Environment(\.dismiss) private var dismiss
    var access: AIAppsAccessModel

    @State private var editing: UUID?
    @State private var creating = false
    @State private var deleting: UUID?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetTitle(title: "AI App Roles", systemImage: "lock.shield",
                       subtitle: "Custom roles you made for AI apps on this Mac. Each can be used for any app and vault; changing one changes every grant that uses it.")
            SheetScroll(spacing: 16) {
                if access.customRoles.isEmpty {
                    Text("No custom roles yet. The basic roles (\(access.basicRoles.map(\.name).joined(separator: ", "))) are always there.")
                        .font(.secondaryText).foregroundStyle(.fgSubtle).fixedSize(horizontal: false, vertical: true)
                } else {
                    InspectorList {
                        ForEach(access.customRoles) { role in
                            InspectorRow(systemImage: "lock.shield", title: role.name,
                                         subtitle: role.description.isEmpty ? nil : role.description) {
                                Text(AccessFormat.count(access.uses(role.ref), "grant"))
                                    .font(.secondaryText).foregroundStyle(.fgSubtle).monospacedDigit()
                                PermissionMeter(granted: role.granted.count, total: access.permissions.count)
                                if case .custom(let id) = role.ref {
                                    Button("Edit\u{2026}") { editing = id }.controlSize(.small)
                                    Button("Delete\u{2026}", role: .destructive) { deleting = id }.controlSize(.small)
                                }
                            }
                            if role.id != access.customRoles.last?.id { Divider().opacity(0.4) }
                        }
                    }
                }
                if let problem {
                    Text(problem).font(.bodyText).toned(.danger).fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Button("New Custom Role\u{2026}") { creating = true }
                    .disabled(access.state.book == nil)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 600)
        .vaulthallaSheet(isPresented: $creating) { AIAppRoleEditorSheet(access: access, editing: nil) }
        .vaulthallaSheet(item: .init(get: { editing.map(RoleID.init) }, set: { editing = $0?.id })) { item in
            AIAppRoleEditorSheet(access: access, editing: item.id)
        }
        .vaulthallaSheet(item: .init(get: { deleting.map(RoleID.init) }, set: { deleting = $0?.id })) { item in
            DeleteAIAppRoleSheet(access: access, id: item.id)
        }
    }

    struct RoleID: Identifiable { let id: UUID }
}

/// Deleting a custom role. Unused: confirm. In use: the owner chooses where its grants go (another role, or no access);
/// nothing is chosen for them.
private struct DeleteAIAppRoleSheet: View {
    @Environment(\.dismiss) private var dismiss
    var access: AIAppsAccessModel
    var id: UUID

    enum Destination: Hashable {
        case role(AccessRoleRef)
        case removeAccess
    }

    @State private var destination: Destination?
    @State private var problem: String?

    var body: some View {
        let ref = AccessRoleRef.custom(id)
        let name = access.roleName(ref)
        let uses = access.uses(ref)
        VStack(alignment: .leading, spacing: 16) {
            SheetTitle(title: "Delete \u{201C}\(name)\u{201D}?", systemImage: "trash", tone: .danger,
                       subtitle: uses == 0 ? "No AI app uses it. It is removed from this Mac."
                                           : "\(AccessFormat.count(uses, "grant")) use it. Choose what those apps get instead.")
            if uses > 0 {
                Picker("Their access", selection: $destination) {
                    Text("Choose\u{2026}").tag(Destination?.none)
                    Divider()
                    ForEach(access.roles.filter { $0.ref != ref }) { role in
                        Text(role.name).tag(Destination?.some(.role(role.ref)))
                    }
                    Divider()
                    Text("Remove their access").tag(Destination?.some(.removeAccess))
                }
                if case .role(let other)? = destination, let role = access.role(other) {
                    Text("They get \(role.name): \(AccessWords.summary(role.granted).can)")
                        .font(.secondaryText).foregroundStyle(.fgMuted).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let problem {
                Text(problem).font(.bodyText).toned(.danger).fixedSize(horizontal: false, vertical: true)
            }
            SheetButtons(primary: "Delete Role", role: .destructive, running: false, enabled: uses == 0 || destination != nil) {
                let go: AIAppGrants.Reassignment = switch destination {
                case .role(let other)?: .to(other)
                case .removeAccess?: .removeAccess
                case nil: .refuseIfUsed
                }
                problem = access.deleteRole(id, grantsGo: go)
                if problem == nil { dismiss() }
            }
        }
        .padding(22)
        .frame(width: 460)
    }
}
