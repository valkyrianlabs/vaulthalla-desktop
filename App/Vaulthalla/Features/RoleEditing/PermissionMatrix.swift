import SwiftUI

/// The shared role editor's permission pieces (see PermissionCatalog.swift): the grouped checklist, its cards and the
/// granted meter, over ``PermissionEntry``. The Servers space's role editor and This Mac's AI app roles both use them.

/// A grouped checklist (the web's PermissionMatrix): every permission with a readable label and the server's
/// description, a switch each, a bulk grant/revoke per group, search, and granted/not-granted filters.
struct PermissionMatrix: View {
    enum Show: String, CaseIterable, Identifiable {
        case all = "All", granted = "Granted", denied = "Not Granted"
        var id: Self { self }
    }

    var kind: RoleKind
    var permissions: [PermissionEntry]
    @Binding var values: [String: Bool]
    var readOnly: Bool
    /// Why a permission can't be granted by this account (it stays revocable); nil when nothing is locked.
    var locked: ((String) -> String?)?
    var changed: Set<String>
    /// What to say when there are no permissions at all.
    var emptyCatalog = "The node returned no permissions for this role type."

    @State private var search = ""
    @State private var show = Show.all

    var body: some View {
        let groups = PermissionCatalog.groups(kind, permissions)
        let visible = filtered(groups)
        let granted = permissions.filter { values[$0.qualified] == true }.count

        VStack(spacing: 0) {
            HStack(spacing: 12) {
                TextField("Search permissions", text: $search)
                    .findField($search)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                Picker("Show", selection: $show) {
                    ForEach(Show.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                Text("\(granted) of \(permissions.count) granted")
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
                    .monospacedDigit()
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)

            ScrollView {
                if visible.isEmpty {
                    Text(emptyText)
                        .foregroundStyle(.fgSubtle)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                } else {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 14, alignment: .top),
                                        GridItem(.flexible(), spacing: 14, alignment: .top)],
                              alignment: .leading, spacing: 14) {
                        ForEach(visible) { group in
                            GroupCard(group: group, full: groups.first { $0.key == group.key } ?? group,
                                      values: $values, readOnly: readOnly, locked: locked, changed: changed)
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.bottom, 18)
                }
            }
        }
    }

    private var emptyText: String {
        if !search.isEmpty { return "No permission matches “\(search)”." }
        if permissions.isEmpty { return emptyCatalog }
        return show == .granted ? "This role grants nothing yet." : "This role grants everything."
    }

    private func filtered(_ groups: [PermissionCatalog.Group]) -> [PermissionCatalog.Group] {
        let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
        return groups.compactMap { group in
            var group = group
            group.items = group.items.filter { item in
                let on = values[item.qualified] == true
                if show == .granted, !on { return false }
                if show == .denied, on { return false }
                guard !needle.isEmpty else { return true }
                return [item.label, item.description, item.qualified, group.label]
                    .contains { $0.lowercased().contains(needle) }
            }
            return group.items.isEmpty ? nil : group
        }
    }
}

private struct GroupCard: View {
    var group: PermissionCatalog.Group
    /// The whole group: the bulk toggle acts on all of it, not just the filtered rows.
    var full: PermissionCatalog.Group
    @Binding var values: [String: Bool]
    var readOnly: Bool
    var locked: ((String) -> String?)?
    var changed: Set<String>

    var body: some View {
        let on = full.items.filter { values[$0.qualified] == true }.count
        let all = on == full.items.count

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(group.label)
                            .font(.bodyText.weight(.semibold))
                            .foregroundStyle(.fg)
                        Text("\(on)/\(full.items.count)")
                            .font(.secondaryText)
                            .foregroundStyle(.fgSubtle)
                            .monospacedDigit()
                    }
                    if let hint = group.hint {
                        Text(hint)
                            .font(.secondaryText)
                            .foregroundStyle(.fgSubtle)
                    }
                }
                Spacer()
                if !readOnly {
                    Button(all ? "Revoke All" : "Grant All") { bulk(grant: !all) }
                        .controlSize(.small)
                        .help(all ? "Revoke every \(group.label) permission"
                                  : "Grant every \(group.label) permission you can grant")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider().opacity(0.5)

            ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                row(item)
                if index < group.items.count - 1 { Divider().opacity(0.3).padding(.leading, 14) }
            }
        }
        .panelSurface(radius: Theme.radiusCard)
    }

    private func row(_ item: PermissionCatalog.Item) -> some View {
        let value = values[item.qualified] == true
        let lockReason = value ? nil : locked?(item.qualified)
        let isChanged = changed.contains(item.qualified)
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.label)
                        .foregroundStyle(value ? Color.fg : Color.fgMuted)
                    if isChanged {
                        Circle().fill(Color.accentFill).frame(width: 6, height: 6)
                            .accessibilityLabel("changed")
                    }
                }
                Text(item.description)
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .help(item.qualified)
            Spacer(minLength: 0)
            if let lockReason, !readOnly {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .font(.secondaryText)
                        .foregroundStyle(.fgFaint)
                    Toggle(item.label, isOn: .constant(false))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .disabled(true)
                }
                .help(lockReason)
            } else {
                Toggle(item.label, isOn: binding(item.qualified))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(readOnly)
            }
        }
        .font(.bodyText)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(isChanged ? Color.accentSoft.opacity(0.5) : .clear)
    }

    private func binding(_ qualified: String) -> Binding<Bool> {
        Binding(get: { values[qualified] == true }, set: { values[qualified] = $0 })
    }

    /// Bulk grant skips what this account can't grant; bulk revoke always applies.
    private func bulk(grant: Bool) {
        for item in full.items {
            if grant, values[item.qualified] != true, locked?(item.qualified) != nil { continue }
            values[item.qualified] = grant
        }
    }
}

/// "12 / 40" with a small bar.
struct PermissionMeter: View {
    var granted: Int
    var total: Int

    var body: some View {
        if total == 0 {
            Text("—").foregroundStyle(.fgFaint)
        } else {
            HStack(spacing: 8) {
                Capsule()
                    .fill(.surface3)
                    .frame(width: 44, height: 4)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(Color.accentFill)
                            .frame(width: 44 * Double(granted) / Double(total), height: 4)
                    }
                HStack(spacing: 0) {
                    Text("\(granted)")
                        .foregroundStyle(.fgMuted)
                    Text(" / \(total)")
                        .foregroundStyle(.fgFaint)
                }
            }
            .monospacedDigit()
            .help("\(granted) of \(total) permissions granted")
        }
    }
}
