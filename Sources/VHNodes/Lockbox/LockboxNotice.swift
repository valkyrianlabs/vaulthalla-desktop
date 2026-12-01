import Foundation
public import VHCore

/// The notification for a lockbox this Mac can open that became `sealed` (design/mac-experience.md §6): one per
/// lockbox (a stable id, so a repeat replaces it), never for a muted node or while that node's Lockboxes section is in
/// front, and taken back once the lockbox leaves `sealed`.
public struct LockboxNotification: Sendable, Hashable {
    public var id: String
    public var title: String
    public var body: String
}

public enum LockboxNotice {
    /// What the app knows when `lockbox.changed` arrives.
    public struct Facts: Sendable, Hashable {
        public var state: LockboxState
        /// This Mac holds the lockbox's key.
        public var holdsKey: Bool
        /// The person muted the node (Settings ▸ Notifications).
        public var muted: Bool
        /// The window is frontmost and showing this node's Lockboxes section: the screen already says it.
        public var sectionOnScreen: Bool
        /// The master switch and the "A lockbox is ready to open" switch are both on.
        public var enabled: Bool

        public init(state: LockboxState, holdsKey: Bool, muted: Bool, sectionOnScreen: Bool, enabled: Bool) {
            self.state = state
            self.holdsKey = holdsKey
            self.muted = muted
            self.sectionOnScreen = sectionOnScreen
            self.enabled = enabled
        }
    }

    /// `<node>|lockbox.sealed|<lockbox id>`, as §6 names one thing.
    public static func id(node: NodeID, lockbox: String) -> String {
        "\(node.rawValue)|\(FleetNotice.lockboxSealed.rawValue)|\(lockbox)"
    }

    public static func shouldPost(_ facts: Facts) -> Bool {
        facts.state == .sealed && facts.holdsKey && facts.enabled && !facts.muted && !facts.sectionOnScreen
    }

    /// A delivered notification is about a sealed answer: once the lockbox is anything else, it is old news.
    public static func shouldWithdraw(_ state: LockboxState) -> Bool { state != .sealed }

    /// Title: the lockbox. Body: it is ready to open here, and on which node.
    public static func sealed(node: NodeID, nodeName: String, lockboxID: String, title: String) -> LockboxNotification {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return LockboxNotification(
            id: id(node: node, lockbox: lockboxID),
            title: trimmed.isEmpty ? LockboxCopy.untitled : trimmed,
            body: "The answer arrived on \(nodeName) and is ready to open on this Mac.")
    }
}
