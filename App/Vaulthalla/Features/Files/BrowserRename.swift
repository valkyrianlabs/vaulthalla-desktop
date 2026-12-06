import AppKit
import VHNodes

/// One field editor for a native file browser. The label displays the listed name until the server accepts a rename.
final class BrowserRenameEditor: NSObject, NSTextFieldDelegate {
    private var active: (item: FileItem, field: NSTextField)?
    private let ended: () -> Void
    private let commit: (FileItem, String) -> Void

    init(ended: @escaping () -> Void, commit: @escaping (FileItem, String) -> Void) {
        self.ended = ended
        self.commit = commit
    }

    var isEditing: Bool { active != nil }

    func isEditing(_ field: NSTextField) -> Bool { active?.field === field }

    func start(item: FileItem, field: NSTextField) -> Bool {
        if isEditing(field) { return true }
        guard active == nil, field.window != nil else { return false }
        active = (item, field)
        field.delegate = self
        field.isSelectable = true
        field.isEditable = true
        field.selectText(nil)
        guard let editor = field.currentEditor() else {
            cancel()
            return false
        }
        editor.selectedRange = FileNameEditing.selection(name: item.name, isDirectory: item.isDirectory)
        return true
    }

    func cancel() {
        finish(name: nil, closeEditor: true)
    }

    private func finish(name: String?, closeEditor: Bool) {
        guard let (item, field) = active else { return }
        active = nil
        if closeEditor { field.abortEditing() }
        field.stringValue = item.name
        field.isEditable = false
        field.isSelectable = false
        field.delegate = nil
        ended()
        if let name, name != item.name { commit(item, name) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard active?.field === control else { return false }
        let name: String?
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)):
            name = nil
        case #selector(NSResponder.insertNewline(_:)):
            name = textView.string
        default:
            return false
        }
        let browser = control.enclosingScrollView?.documentView
        finish(name: name, closeEditor: true)
        control.window?.makeFirstResponder(browser)
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = active?.field, notification.object as? NSTextField === field else { return }
        finish(name: field.stringValue, closeEditor: false)
    }
}

/// Observes the name without delaying AppKit's selection, drag or double-click events.
final class BrowserRenameGesture: NSGestureRecognizer {
    private var click = RenameClick()
    private var pending: DispatchWorkItem?
    private let nameAt: (NSPoint) -> VaultPath?
    private let isSelected: (VaultPath) -> Bool
    private let request: (VaultPath) -> Void

    init(nameAt: @escaping (NSPoint) -> VaultPath?, isSelected: @escaping (VaultPath) -> Bool,
         request: @escaping (VaultPath) -> Void) {
        self.nameAt = nameAt
        self.isSelected = isSelected
        self.request = request
        super.init(target: nil, action: nil)
        delaysPrimaryMouseButtonEvents = false
        pressureConfiguration = NSPressureConfiguration(pressureBehavior: .primaryDeepClick)
    }

    required init?(coder: NSCoder) { nil }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        pending?.cancel()
        let path = hitName(event)
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        click.press(on: path, selected: path.map(isSelected) ?? false,
                    singleUnmodifiedClick: event.clickCount == 1 && modifiers.isEmpty)
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        click.cancel()
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        if let path = click.release(on: hitName(event)) {
            let work = DispatchWorkItem { [weak self] in self?.renameIfSelected(path) }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
        }
        state = .failed
    }

    override func pressureChange(with event: NSEvent) {
        super.pressureChange(with: event)
        guard event.stage == 2, let path = click.deepClick(on: hitName(event)) else { return }
        DispatchQueue.main.async { [weak self] in self?.renameIfSelected(path) }
    }

    override func reset() {
        super.reset()
        click.cancel()
    }

    private func hitName(_ event: NSEvent) -> VaultPath? {
        guard let view, view.window === event.window else { return nil }
        return nameAt(view.convert(event.locationInWindow, from: nil))
    }

    private func renameIfSelected(_ path: VaultPath) {
        guard view?.window?.isKeyWindow == true, isSelected(path) else { return }
        request(path)
    }
}
