import AppKit

/// Prints the recovery code on one page with its fingerprint and what it is for.
enum RecoveryCodePrinter {
    static func print(code: String, fingerprint: String) {
        let text = NSMutableAttributedString()
        let title: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 18)]
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12)]
        let mono: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 20, weight: .semibold)]
        text.append(NSAttributedString(string: "Vaulthalla Cloud recovery key\n\n", attributes: title))
        text.append(NSAttributedString(string: "\(code)\n\n", attributes: mono))
        text.append(NSAttributedString(string: "Fingerprint: \(fingerprint)\n\n", attributes: body))
        text.append(NSAttributedString(string: "With this recovery key, your files can be recovered even if you lose every device and Vaulthalla Cloud is unavailable. Nobody else has a copy. Keep it like a house key: whoever has it and reaches your storage can open your vaults.\n", attributes: body))
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 468, height: 648))
        view.textStorage?.setAttributedString(text)
        let operation = NSPrintOperation(view: view)
        operation.jobTitle = "Vaulthalla recovery key"
        operation.run()
    }
}
