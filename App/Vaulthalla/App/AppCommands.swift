import SwiftUI
import VHAppLock

struct AppCommands: Commands {
    let model: AppModel
    /// Files' vaults while Files shows: Node ▸ Vault.
    @FocusedValue(\.filesVaultMenu) private var filesVaults
    /// Files' info sidebar while Files shows: View ▸ Show Info.
    @FocusedValue(\.filesInfoMenu) private var filesInfo

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            CheckForUpdatesButton()
        }

        // The app lock (Settings ▸ Security): lock every window and the menu bar panel now.
        CommandGroup(after: .appSettings) {
            Button("Lock Vaulthalla", systemImage: "lock") { model.lock.lock(.command) }
                .keyboardShortcut("l", modifiers: [.command, .control])
                .disabled(!model.lock.canLock)
        }

        CommandGroup(replacing: .newItem) {
            Button("Add Node…") { model.presentAddNode() }
                .keyboardShortcut("n")
        }

        // Finder's shortcut for the sidebar. Replaces the system item so there's exactly one.
        CommandGroup(replacing: .sidebar) {
            Button(model.columnVisibility == .detailOnly ? "Show Sidebar" : "Hide Sidebar") {
                model.toggleSidebar()
            }
            .keyboardShortcut("s", modifiers: [.command, .option])
            // Files' info sidebar, beside the other sidebar (the Inspector shortcut other sections use).
            if let info = filesInfo {
                Button(info.shown ? "Hide Info" : "Show Info") { info.toggle() }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                    .disabled(!info.available)
            }
        }

        FindCommands()
        PaletteCommands(model: model)

        // The visible screen refetches what it shows.
        CommandGroup(before: .sidebar) {
            Button("Refresh") { model.refreshVisible() }
                .keyboardShortcut("r")
                .disabled(!model.canRefreshVisible)
            Button("Reset Window Navigation") { model.resetWindowNavigation() }
                .disabled(model.lock.isLocked)
            Divider()
            // The Overview's pages, like Activity Monitor's tabs.
            ForEach(Array(HealthPage.allCases.enumerated()), id: \.element) { position, page in
                Button(page == .summary ? "Overview" : "Health: \(page.title)") { model.openHealth(page) }
                    .keyboardShortcut(KeyEquivalent(Character(String(position + 1))), modifiers: [.command, .option])
                    .disabled(model.selectedNodeID == nil)
            }
            Divider()
        }

        // Help ▸ Report a Problem…: a redacted bundle the person reads first (design/mac-experience.md §8).
        CommandGroup(after: .help) {
            Button("Report a Problem…") {
                model.reportRequest = ReportRequest(origin: model.selectedNodeID.map { .node($0) } ?? .general)
                MainWindow.show()
            }
        }

        CommandMenu("Node") {
            if model.lock.isLocked {
                // No node names in the menu while the app is locked.
                Button("Vaulthalla Is Locked") {}
                    .disabled(true)
            } else {
                nodeMenu
            }
        }
    }

    @ViewBuilder private var nodeMenu: some View {
        Button("All Nodes") { model.showAllNodes() }
            .keyboardShortcut("0")

        Divider()

        if model.nodes.isEmpty {
            Button("No Nodes") {}
                .disabled(true)
        }
        ForEach(Array(model.nodes.prefix(9).enumerated()), id: \.element.id) { position, node in
            Button(node.displayName) { model.selectNode(atPosition: position) }
                .keyboardShortcut(KeyEquivalent(Character(String(position + 1))))
        }

        // The switcher in the sidebar, while one of a server's pages shows.
        Button("Switch Server…") { model.openSwitcher() }
            .keyboardShortcut("k", modifiers: [.command, .shift])
            .disabled(model.showsAllNodes || model.selectedNodeID == nil)

        Divider()

        Menu("Go To") {
            ForEach(model.selectedNode.map(model.sections(for:)) ?? NodeSection.allCases) { section in
                Button(section.title) { model.select(section) }
            }
        }
        .disabled(model.selectedNodeID == nil)

        // Files: the vault to browse, ⌃⌘1…⌃⌘9 like ⌘1…⌘9 for nodes.
        if let vaults = filesVaults {
            Menu("Vault") {
                ForEach(Array(vaults.entries.enumerated()), id: \.element.id) { position, entry in
                    Toggle(entry.name, isOn: Binding(get: { vaults.current == entry.id },
                                                     set: { _ in vaults.open(entry.id) }))
                        .keyboardShortcut(FilesVaultMenu.shortcut(position))
                }
                if !vaults.entries.isEmpty { Divider() }
                Button("Open Vault by ID…") { vaults.openByID() }
            }
        }

        Button("Pair This Mac…") {
            if let id = model.selectedNodeID { model.presentPairing(for: id) }
        }
        .disabled(model.selectedNode.map { $0.pairing.isPaired } ?? true)
    }
}
