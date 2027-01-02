import SwiftUI
import VHCore

struct RootView: View {
    @Environment(AppModel.self) private var model
    @SceneStorage("shell.selection") private var storedSelection = RestorableSelection()
    /// What the window opened on.
    @State private var opening: RestorableSelection?
    @State private var restored = false
    @State private var renameText = ""
    @State private var activity: AppActivity?
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        @Bindable var model = model

        NavigationSplitView(columnVisibility: columnVisibility) {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 360)
        } detail: {
            DetailView()
        }
        .id(model.navigationGeneration)
        .frame(minWidth: 980, minHeight: 640)
        .followsKeyFocus()
        .hostsPalette()
        // Logs content laid out bigger than the window, which shows as a blank window (issue #156).
        .background { ContentOverflowProbe { [model = self.model] in "page=\(model.pageName)" } }
        // Window-wide items only. Add Node lives with the nodes (the sidebar's Servers list, ⌘N, File ▸ Add Node…),
        // so the toolbar's one "+" is always the section's own titled "new" action.
        // Where the toolbar draws a surface of its own (beside an inspector, over scrolled content), it is the panel's.
        .toolbarBackground(Color.canvasRaised, for: .windowToolbar)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                CostAlertsBell()
            }
        }
        .vaulthallaSheet(item: $model.sheet) { sheet in
            AddNodeSheet(start: sheet)
        }
        .vaulthallaSheet(item: $model.reportRequest) { request in
            ReportSheet(request: request)
        }
        .alert("Couldn't save the change", isPresented: errorBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert("Can't use this pairing link", isPresented: pairLinkBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.pairLinkProblem ?? "")
        }
        .alert("Can't open this item in Vaulthalla", isPresented: filesLinkBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.filesLinkProblem ?? "")
        }
        .alert("Rename Node", isPresented: renameBinding, presenting: model.nodePendingRename) { node in
            TextField("Name", text: $renameText)
            Button("Rename") { model.rename(node.id, to: renameText) }
                .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        } message: { node in
            Text("Only this Mac sees the name. The node at \(node.endpoint.description) is unchanged.")
        }
        .onChange(of: model.nodePendingRename) { _, node in
            renameText = node?.displayName ?? ""
        }
        .confirmationDialog(
            "Remove \(model.nodePendingRemoval?.displayName ?? "this node")?",
            isPresented: removalBinding,
            presenting: model.nodePendingRemoval
        ) { node in
            Button("Remove", role: .destructive) { model.remove(node.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This Mac forgets the node. Nothing changes on the server, where a paired device stays listed until it's revoked.")
        }
        .onAppear {
            AppModel.navigationLog.notice("Window shell appeared generation=\(model.navigationGeneration, privacy: .public) restored=\(restored, privacy: .public)")
            if activity == nil {
                activity = AppActivity { [model] active in model.setAppActive(active) }
            }
            guard !restored else { return }
            restored = true
            model.restorableSelection = storedSelection
            opening = model.restorableSelection
            #if DEBUG
            DebugSnapshot.run(model: model, openSettings: openSettings)
            #endif
        }
        .onDisappear { AppModel.navigationLog.notice("Window shell disappeared") }
        .onChange(of: model.restorableSelection) { _, selection in
            if restored, storedSelection != selection { storedSelection = selection }
        }
        // AppKit gives a window its saved state back only after the shell has appeared. It counts while nobody went anywhere yet.
        .onChange(of: storedSelection) { _, saved in
            guard restored, saved != model.restorableSelection else { return }
            if model.restorableSelection == opening {
                AppModel.navigationLog.notice("Window took its saved selection")
                model.restorableSelection = saved
            } else {
                storedSelection = model.restorableSelection
            }
        }
        .preferredColorScheme(.dark)
        .tint(.accentFill)
    }

    private var columnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(get: { model.columnVisibility }, set: { visibility in
            if model.columnVisibility != visibility { model.columnVisibility = visibility }
        })
    }

    private var renameBinding: Binding<Bool> {
        Binding(get: { model.nodePendingRename != nil }, set: { if !$0 { model.nodePendingRename = nil } })
    }

    private var removalBinding: Binding<Bool> {
        Binding(get: { model.nodePendingRemoval != nil }, set: { if !$0 { model.nodePendingRemoval = nil } })
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )
    }

    private var pairLinkBinding: Binding<Bool> {
        Binding(
            get: { model.pairLinkProblem != nil },
            set: { if !$0 { model.pairLinkProblem = nil } }
        )
    }

    private var filesLinkBinding: Binding<Bool> {
        Binding(
            get: { model.filesLinkProblem != nil },
            set: { if !$0 { model.filesLinkProblem = nil } }
        )
    }
}

#if DEBUG
#Preview("Shell · nodes") {
    RootView()
        .environment(PreviewSamples.model())
}

#Preview("Shell · empty") {
    RootView()
        .environment(PreviewSamples.model(nodes: []))
}
#endif
