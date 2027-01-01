import SwiftUI

/// A role's name, description and, for a new one, the role it starts from: the top of the shared role editor (see
/// PermissionCatalog.swift). The caller applies a chosen starting role to its permissions (`onChange` of the selection).
struct RoleDetailsFields<ID: Hashable>: View {
    struct Option: Identifiable {
        var id: ID
        var label: String
    }

    /// The "Start from" row: the roles to copy, in the order shown, and what "nothing" is called.
    struct StartFrom {
        var selection: Binding<ID?>
        var noneLabel: String
        var options: [Option]
        var hint = "Copies that role's permissions as a starting point. The new role keeps its own copy."
    }

    @Binding var name: String
    @Binding var summary: String
    var editable: Bool
    var namePrompt: String
    /// Nil: no "Start from" row (editing a saved role, or nothing to start from).
    var startFrom: StartFrom?

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow {
                Text("Name").foregroundStyle(.fgSubtle)
                TextField("Name", text: $name, prompt: Text(namePrompt))
                    .textFieldStyle(.roundedBorder)
                    .disabled(!editable)
                    .labelsHidden()
            }
            GridRow {
                Text("Description").foregroundStyle(.fgSubtle)
                TextField("Description", text: $summary, prompt: Text("What it's for"))
                    .textFieldStyle(.roundedBorder)
                    .disabled(!editable)
                    .labelsHidden()
            }
            if let startFrom {
                GridRow {
                    Text("Start from").foregroundStyle(.fgSubtle)
                    VStack(alignment: .leading, spacing: 4) {
                        Picker("Start from", selection: startFrom.selection) {
                            Text(startFrom.noneLabel).tag(ID?.none)
                            Divider()
                            ForEach(startFrom.options) { option in
                                Text(option.label).tag(ID?.some(option.id))
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Text(startFrom.hint)
                            .font(.secondaryText)
                            .foregroundStyle(.fgSubtle)
                    }
                }
            }
        }
        .font(.bodyText)
    }
}
