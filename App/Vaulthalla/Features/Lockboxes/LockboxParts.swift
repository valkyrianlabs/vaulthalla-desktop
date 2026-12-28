import AppKit
import Foundation
import VHContract
import VHCore
import VHNodes

extension AppModel {
    /// A node pushed `lockbox.changed`. When a lockbox this Mac can open became `sealed`, say so once (design/
    /// mac-experience.md §6): not for a muted node, not while that node's Lockboxes section is in front, not with the
    /// switch off. Once it is anything else, a delivered notification about it is taken back.
    func lockboxChanged(_ change: LockboxChange, on id: NodeID) {
        let noticeID = LockboxNotice.id(node: id, lockbox: change.lockboxID)
        if LockboxNotice.shouldWithdraw(change.state) {
            NotificationHub.shared.withdraw(id: noticeID)
            return
        }
        guard let node = node(withID: id), let flows = lockboxCoordinator(for: id) else { return }
        let facts = LockboxNotice.Facts(
            state: change.state, holdsKey: flows.holdsKey(for: change.lockboxID), muted: preferences.isMuted(id),
            sectionOnScreen: isShowing(.lockboxes, of: id), enabled: fleet.settings.allows(.lockboxSealed))
        guard LockboxNotice.shouldPost(facts) else { return }
        Task { [weak self] in
            // The title from the node (the push carries only the id and the state); a lockbox it can't name now is
            // still worth saying.
            let title = (try? await flows.lockboxes.get(id: change.lockboxID).title) ?? ""
            guard let self, self.node(withID: id) != nil else { return }
            let note = LockboxNotice.sealed(node: id, nodeName: node.displayName, lockboxID: change.lockboxID,
                                            title: title)
            NotificationHub.shared.post(id: note.id, title: note.title, body: note.body,
                                        sound: FleetNotice.lockboxSealed.playsSound,
                                        category: NotificationHub.fleetCategory, route: .lockboxes(id))
        }
    }

    /// The window is frontmost and showing this section of the node: the screen already says it.
    func isShowing(_ section: NodeSection, of id: NodeID) -> Bool {
        NSApp.isActive && MainWindow.isVisible && !showsAllNodes && selectedNodeID == id && selectedSection == section
    }
}

extension LockboxOpener {
    var systemImage: String {
        switch self {
        case .thisMac: "laptopcomputer"
        case .otherDevice: "desktopcomputer"
        case .console: "globe"
        case .other: "questionmark.circle"
        }
    }
}

extension LockboxTone {
    var statusTone: StatusTone {
        switch self {
        case .ok: .ok
        case .info: .info
        case .warn: .warn
        case .danger: .danger
        case .neutral: .unknown
        }
    }
}

/// Lockbox dates: "Oct 24, 14:05", with the year only when it isn't this year.
enum LockboxDate {
    static func short(_ date: Date) -> String {
        let sameYear = Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
        return date.formatted(sameYear ? .dateTime.month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year())
    }

    static func moment(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// The general pasteboard for lockbox values only (``ConcealedClipboard``): the value and the concealed marker, and
/// an empty pasteboard when it is cleared. Share links and other text use `ShareClipboard`.
final class SystemConcealedPasteboard: ConcealedPasteboard {
    func writeConcealed(_ text: String) -> Int {
        let board = NSPasteboard.general
        board.declareTypes([.string, NSPasteboard.PasteboardType(ConcealedClipboard.concealedType)], owner: nil)
        board.setString(text, forType: .string)
        board.setData(Data(), forType: NSPasteboard.PasteboardType(ConcealedClipboard.concealedType))
        return board.changeCount
    }

    var changeCount: Int { NSPasteboard.general.changeCount }

    func clear() {
        NSPasteboard.general.clearContents()
    }
}

enum LockboxClipboard {
    /// One for the app: a newer copy restarts the 90-second clear wherever it came from.
    static let shared = ConcealedClipboard(pasteboard: SystemConcealedPasteboard())
}
