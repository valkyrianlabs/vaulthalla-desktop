public import Foundation

public enum FileNameEditing {
    /// AppKit indexes the field editor in UTF-16.
    public static func selection(name: String, isDirectory: Bool) -> NSRange {
        let text = name as NSString
        let suffixLength = (text.pathExtension as NSString).length
        let length = isDirectory || suffixLength == 0 ? text.length : text.length - suffixLength - 1
        return NSRange(location: 0, length: length)
    }
}

/// Tracks one press over a file name. The AppKit adapter delays single clicks until a double click is ruled out.
public struct RenameClick {
    private var candidate: VaultPath?
    private var wasSelected = false

    public init() {}

    public mutating func press(on path: VaultPath?, selected: Bool, singleUnmodifiedClick: Bool) {
        candidate = singleUnmodifiedClick ? path : nil
        wasSelected = selected
    }

    public mutating func cancel() { candidate = nil }

    public mutating func release(on path: VaultPath?) -> VaultPath? {
        defer { cancel() }
        return wasSelected && candidate == path ? candidate : nil
    }

    public mutating func deepClick(on path: VaultPath?) -> VaultPath? {
        defer { cancel() }
        return candidate == path ? candidate : nil
    }
}
