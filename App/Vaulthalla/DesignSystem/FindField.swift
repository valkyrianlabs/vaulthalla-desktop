import AppKit
import SwiftUI

extension View {
    /// The page's filter in the toolbar. ⌘F puts the keyboard there, also where the toolbar has folded it into a button; Escape clears
    /// it, and once it is empty gives the keyboard back to the list.
    func toolbarFilter(_ text: Binding<String>, prompt: String) -> some View {
        modifier(ToolbarFilter(text: text, prompt: prompt))
    }

    /// The same for a filter that stands in the page or sheet itself: goes on its `TextField`.
    func findField(_ text: Binding<String>) -> some View {
        modifier(InlineFilter(text: text))
    }
}

private struct ToolbarFilter: ViewModifier {
    @Binding var text: String
    var prompt: String

    @State private var isShown = false
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .background {
                FindMark(text: $text, isFocused: isFocused) { (isShown, isFocused) = (true, true) } leave: { (isShown, isFocused) = (false, false) }
                    .accessibilityHidden(true)
            }
            .searchable(text: $text, isPresented: $isShown, placement: .toolbar, prompt: Text(prompt))
            .searchFocused($isFocused)
    }
}

private struct InlineFilter: ViewModifier {
    @Binding var text: String
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .focused($isFocused)
            .background {
                // Left by what gets the keyboard next: said here too, SwiftUI would take it from the list again.
                FindMark(text: $text, isFocused: isFocused) { isFocused = true } leave: {}
                    .accessibilityHidden(true)
            }
    }
}

/// ⌘F, in the Edit menu. Never dimmed: SwiftUI redraws a command's state only when its menu opens, and the shortcut of one that was
/// dimmed when the app started would stay dead until then.
struct FindCommands: Commands {
    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Find", systemImage: "magnifyingglass") { FindFields.shared.find() }
                .keyboardShortcut("f")
        }
    }
}

/// The filters on screen, in every window and sheet.
final class FindFields {
    static let shared = FindFields()

    private var fields: [Weak] = []
    private var escape: Any?

    private struct Weak { weak var field: FindMark.Probe? }

    /// The one in `window`: of several, the one that came last.
    private func field(in window: NSWindow?) -> FindMark.Probe? {
        guard let window else { return nil }
        return fields.reversed().lazy.compactMap(\.field).first { $0.window === window && !$0.isHiddenOrHasHiddenAncestor }
    }

    func find() {
        guard let window = NSApp.keyWindow, let field = field(in: window) else { return NSSound.beep() }
        field.find?()
        // What is there already is typed over, as in every Mac app.
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            if let editor = window.fieldEditor(false, for: nil) as? NSTextView, window.firstResponder === editor { editor.selectAll(nil) }
        }
    }

    fileprivate func changed(_ field: FindMark.Probe) {
        fields.removeAll { $0.field == nil || $0.field === field }
        if field.window != nil { fields.append(Weak(field: field)) }
        if escape == nil {
            escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                MainActor.assumeIsolated { FindFields.shared.escapes(event) } ? nil : event
            }
        }
    }

    /// Escape in a filter: clears it, and leaves it once it is empty.
    private func escapes(_ event: NSEvent) -> Bool {
        guard event.keyCode == 53, event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]),
              let window = event.window, let field = field(in: window), field.isFocused,
              let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, !editor.hasMarkedText() else { return false }
        if editor.string.isEmpty { field.giveBack() } else { field.clear?() }
        return true
    }
}

/// Stands where a filter's page is, so that the window's ⌘F and Escape find both the filter and its list.
private struct FindMark: NSViewRepresentable {
    @Binding var text: String
    var isFocused: Bool
    var find: () -> Void
    var leave: () -> Void

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ probe: Probe, context: Context) {
        probe.isFocused = isFocused
        (probe.find, probe.leave, probe.clear) = (find, leave, { text = "" })
    }

    final class Probe: NSView {
        var isFocused = false
        var find, leave, clear: (() -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            FindFields.shared.changed(self)
        }

        func giveBack() {
            leave?()
            window?.makeFirstResponder(list)
        }

        /// The nearest table or grid: the page's own, never the sidebar's.
        private var list: NSView? {
            var around = superview
            while let place = around {
                if let list = place.firstList { return list }
                around = place.superview
            }
            return nil
        }
    }
}

private extension NSView {
    var firstList: NSView? {
        guard !isHidden else { return nil }
        if self is NSTableView || self is NSCollectionView { return self }
        return subviews.lazy.compactMap(\.firstList).first
    }
}
