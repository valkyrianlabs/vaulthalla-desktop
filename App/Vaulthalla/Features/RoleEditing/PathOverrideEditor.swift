import SwiftUI

/// Path overrides on one grant of a vault role, in the shared role editor (see PermissionCatalog.swift): the list of a
/// grant's overrides and the form that adds one. The Servers space edits a vault assignment's overrides with them (on
/// the daemon), This Mac an AI app's grant (in its keychain item); each supplies the data and the actions.

/// One override as the editor lists it.
struct PathOverrideItem: Identifiable, Hashable {
    var id: String
    /// The qualified permission ("vault.fs.files.download").
    var permission: String
    /// The permission's description, from its source.
    var help: String
    var glob: String
    /// "allow" or "deny" (a value neither shows no choice).
    var effect: String
    var enabled: Bool
}

/// A grant's overrides: the permission and pattern, allow or deny, on or off, and remove.
struct PathOverrideList: View {
    var items: [PathOverrideItem]
    var busy: Bool
    var setEffect: (PathOverrideItem, String) -> Void
    var setEnabled: (PathOverrideItem, Bool) -> Void
    var remove: (PathOverrideItem) -> Void

    var body: some View {
        if items.isEmpty {
            Text("No overrides: the role alone decides.")
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
        } else {
            InspectorList {
                ForEach(items) { item in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(PermissionCatalog.longLabel(.vault, item.permission))
                                .foregroundStyle(item.enabled ? Color.fg : Color.fgSubtle)
                                .help(item.help)
                            Text(item.glob.isEmpty ? "/" : item.glob)
                                .font(.secondaryCode)
                                .foregroundStyle(.fgSubtle)
                        }
                        Spacer(minLength: 0)
                        Picker("Effect", selection: Binding(get: { item.effect }, set: { setEffect(item, $0) })) {
                            Text("Allow").tag("allow")
                            Text("Deny").tag("deny")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        Toggle("Enabled", isOn: Binding(get: { item.enabled }, set: { setEnabled(item, $0) }))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                            .help(item.enabled ? "Turn this override off" : "Turn this override on")
                        Button("Remove", systemImage: "trash") { remove(item) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .foregroundStyle(.fgSubtle)
                            .help("Remove this override")
                    }
                    .font(.bodyText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    if item.id != items.last?.id { Divider().opacity(0.4) }
                }
            }
            .disabled(busy)
        }
    }
}

/// Adding an override: a file or folder permission, deny or allow, and a vault-absolute pattern.
struct PathOverrideAddForm<Problem: View>: View {
    /// The file and folder permissions to choose from; nil while they load.
    var permissions: [PermissionEntry]?
    @Binding var permission: String
    /// "deny" or "allow".
    @Binding var effect: String
    @Binding var pattern: String
    /// What is wrong with the pattern as typed, in words; nil when nothing is.
    var patternProblem: String?
    var busy: Bool
    var add: () -> Void
    /// The last failure to add, under the form.
    @ViewBuilder var problem: Problem

    private var trimmedPattern: String { pattern.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        let chosen = permissions?.first { $0.qualified == permission }
        VStack(alignment: .leading, spacing: 10) {
            Text("Add an override")
                .font(.bodyText.weight(.semibold))
                .foregroundStyle(.fg)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Permission").foregroundStyle(.fgSubtle)
                    Picker("Permission", selection: $permission) {
                        Text(permissions == nil ? "Loading…" : "Choose a file or folder permission…").tag("")
                        ForEach(permissions ?? [], id: \.qualified) { item in
                            Text(PermissionCatalog.longLabel(.vault, item.qualified)).tag(item.qualified)
                        }
                    }
                    .labelsHidden()
                }
                GridRow {
                    Text("Effect").foregroundStyle(.fgSubtle)
                    Picker("Effect", selection: $effect) {
                        Text("Deny").tag("deny")
                        Text("Allow").tag("allow")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                GridRow {
                    Text("Path pattern").foregroundStyle(.fgSubtle)
                    VStack(alignment: .leading, spacing: 3) {
                        TextField("Path pattern", text: $pattern, prompt: Text("/docs/**"))
                            .textFieldStyle(.roundedBorder)
                            .font(.secondaryCode)
                            .labelsHidden()
                        Text(patternProblem ?? chosen?.description ?? "Vault-relative glob: /docs/**, /finance/*.csv")
                            .font(.secondaryText)
                            .foregroundStyle(patternProblem == nil ? Color.fgSubtle : StatusTone.danger.color)
                    }
                }
            }
            .font(.bodyText)
            problem
            HStack {
                Spacer()
                Button("Add Override") { add() }
                    .disabled(permission.isEmpty || trimmedPattern.isEmpty || patternProblem != nil || busy)
            }
        }
        .padding(14)
        .panelSurface(radius: Theme.radiusCard)
    }
}
