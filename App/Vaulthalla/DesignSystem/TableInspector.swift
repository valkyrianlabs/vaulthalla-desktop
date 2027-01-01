import AppKit
import SwiftUI

extension View {
    /// The details of a table's selected row: a column beside the table where the window has room for both, and where it
    /// hasn't, a panel over the table's far side, so the table keeps its columns. The panel has a close button, Escape
    /// closes it too, and it comes back with the next row somebody clicks; the arrow keys only walk the table, and Return or Space
    /// opens it (``InspectorRule``). ``InspectorButton`` shows and hides either.
    ///
    /// `subject` is what is selected, nil while there is nothing to show.
    func tableInspector<Subject: Hashable>(
        isShown: Binding<Bool>, subject: Subject?, min: CGFloat = 300, ideal: CGFloat = 340, max: CGFloat = 460,
        @ViewBuilder content: @escaping () -> some View
    ) -> some View {
        modifier(TableInspector(isShown: isShown, subject: subject, min: min, ideal: ideal, max: max, details: content))
    }
}

extension View {
    /// The details beside a page that scrolls as one (a finding, a vault's check). In a small window they start narrower, so the
    /// page keeps room for its own tables.
    func pageInspector(isShown: Binding<Bool>, @ViewBuilder content: @escaping () -> some View) -> some View {
        modifier(PageInspector(isShown: isShown, details: content))
    }
}

private struct PageInspector<Details: View>: ViewModifier {
    @Binding var isShown: Bool
    @ViewBuilder var details: () -> Details

    /// From the page's leading edge to the window's other edge; nil until known.
    @State private var room: CGFloat?

    func body(content: Content) -> some View {
        content
            // The content's own minimum width must not reach the inspector's split view.
            .frame(minWidth: 0, maxWidth: .infinity)
            .background { RoomProbe { room = $0 }.accessibilityHidden(true) }
            .inspector(isPresented: $isShown) {
                details().inspectorColumn(min: 320, ideal: (room ?? .infinity) < 800 ? 320 : 380, max: 480)
            }
    }
}

private struct TableInspector<Subject: Hashable, Details: View>: ViewModifier {
    @Binding var isShown: Bool
    var subject: Subject?
    var min: CGFloat
    var ideal: CGFloat
    var max: CGFloat
    @ViewBuilder var details: () -> Details

    /// From the table's leading edge to the window's other edge, whatever is beside the table now; nil until known.
    @State private var room: CGFloat?
    @State private var rule = InspectorRule()
    @State private var keys = TableKeys()

    /// What a table needs to be worth having beside its inspector: its names and about three more columns.
    private static var tableWidth: CGFloat { 600 }

    private var isOpen: Bool { isShown && subject != nil }
    private var isBeside: Bool? { room.map { $0 >= Self.tableWidth + ideal } }

    func body(content: Content) -> some View {
        content
            // The content's own minimum width must not reach the inspector's split view: a Table's column minimums plus
            // the inspector can exceed the window, and SwiftUI then loops AppKit's constraint pass.
            .frame(minWidth: 0, maxWidth: .infinity)
            .background { RoomProbe { room = $0 }.accessibilityHidden(true) }
            .background {
                TableKeysProbe(keys: keys) {
                    guard InspectorRule.opensByKey(isShown: isShown, hasSubject: subject != nil, covers: isBeside == false) else { return false }
                    isShown = true
                    return true
                }
                .accessibilityHidden(true)
            }
            .overlay(alignment: .trailing) {
                ZStack(alignment: .trailing) {
                    if isOpen, isBeside == false {
                        panel.transition(Motion.isReduced ? .opacity : .move(edge: .trailing))
                    }
                }
                .frame(maxHeight: .infinity)
                .clipped()
                .animation(Motion.move(), value: isOpen)
            }
            .inspector(isPresented: Binding(get: { isOpen && isBeside == true }, set: { shown in
                // Only the person's own doing counts, not the column making way for the panel.
                if isBeside == true { isShown = shown }
            })) {
                details().inspectorColumn(min: min, ideal: ideal, max: max)
            }
            .onChange(of: subject) { old, new in
                isShown = rule.selected(isShown: isShown, hadSubject: old != nil, hasSubject: new != nil, byKeys: keys.justWalked,
                                        covers: isBeside == false)
            }
            .onChange(of: isShown) { _, shown in
                if shown { rule.shown() }
            }
            .onChange(of: isBeside) { _, beside in
                if beside == true { isShown = rule.madeRoom(isShown: isShown) }
            }
    }

    private var panel: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("Close", systemImage: "xmark") {
                    rule.close()
                    isShown = false
                }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.fgMuted)
                    .keyboardShortcut(.cancelAction)
                    .help("Close the details (Esc)")
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            Divider().overlay(Color.line)
            details()
                .scrollContentBackground(.hidden)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: ideal)
        .background(Color.canvasRaised.shadow(.drop(color: .black.opacity(0.5), radius: 18, x: -4)))
        .overlay(alignment: .leading) { Rectangle().fill(Color.line).frame(width: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Details")
    }
}

/// What the keys last did, which SwiftUI doesn't say of a selection that changed.
private final class TableKeys {
    fileprivate var walkedAt: TimeInterval?

    /// A key other than the ones that open something, just now.
    var justWalked: Bool { walkedAt.map { ProcessInfo.processInfo.systemUptime - $0 < 1 } ?? false }
}

/// Watches the window's keys for ``TableInspector``: whether they walk, and Return and Space on the page's table, which reach it before
/// the table's own action for them.
private struct TableKeysProbe: NSViewRepresentable {
    var keys: TableKeys
    /// True: the key is used up.
    var open: () -> Bool

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ probe: Probe, context: Context) { (probe.keys, probe.open) = (keys, open) }
    static func dismantleNSView(_ probe: Probe, coordinator: ()) { probe.stop() }

    final class Probe: NSView {
        var keys: TableKeys?
        var open: (() -> Bool)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
                MainActor.assumeIsolated { self?.takes(event) ?? false } ? nil : event
            }
        }

        func stop() {
            monitor.map(NSEvent.removeMonitor)
            monitor = nil
        }

        private func takes(_ event: NSEvent) -> Bool {
            // Return, Enter and Space.
            let opens = event.type == .keyDown && [36, 76, 49].contains(event.keyCode)
            keys?.walkedAt = event.type == .keyDown && !opens ? ProcessInfo.processInfo.systemUptime : nil
            guard opens, event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]), let window, event.window === window,
                  let table = window.firstResponder as? NSTableView, table === nearestTable() else { return false }
            return open?() ?? false
        }
    }
}

/// Tells how wide the window is from this view's leading edge on. SwiftUI knows only the view's own width, which changes
/// with the very inspector it is to decide about.
private struct RoomProbe: NSViewRepresentable {
    var changed: (CGFloat) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ probe: Probe, context: Context) { probe.changed = changed }

    final class Probe: NSView {
        var changed: ((CGFloat) -> Void)?
        private var told: CGFloat?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tellSoon()
        }

        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            tellSoon()
        }

        /// Once the views around it have their places too.
        private func tellSoon() {
            Task { [weak self] in
                guard let self, let content = window?.contentView, bounds.width > 0 else { return }
                let room = content.bounds.width - content.convert(convert(bounds, to: nil), from: nil).minX
                guard room != told else { return }
                told = room
                changed?(room)
            }
        }
    }
}
