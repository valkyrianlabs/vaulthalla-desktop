import Foundation
public import VHLockbox

/// One value of an opened lockbox as the open sheet lists it: its label and how to show it, never the value itself.
/// The value is read with ``OpenedLockbox/reveal(_:)`` only while it is on screen or being copied.
public struct LockboxOpenedItem: Identifiable, Sendable, Hashable {
    public enum Source: Sendable, Hashable {
        /// The template field at this position in ``LockboxPayload/answers``.
        case answer(Int)
        /// A row the client added.
        case extra(Int)
        case note
    }

    public let id: String
    public let label: String
    /// The field's kind; nil for a row the client added and for the note.
    public let kind: LockboxFieldKind?
    public let hint: String
    public let source: Source

    /// Shown on several lines when revealed.
    public var isMultiline: Bool { source == .note || (kind?.isMultiline ?? false) }

    /// For VoiceOver: what the value is, without the value.
    public var accessibilityKind: String {
        switch source {
        case .answer: kind?.title ?? "Answer"
        case .extra: "Added by them"
        case .note: "Note"
        }
    }
}

/// The open sheet's layout of an ``OpenedLockbox``: answers in template order, then what the client added, then the
/// note, and which required fields came back empty.
public struct LockboxOpenedLayout: Sendable, Hashable {
    public let answers: [LockboxOpenedItem]
    public let extras: [LockboxOpenedItem]
    public let note: LockboxOpenedItem?
    /// Labels of required fields that came back empty.
    public let missingRequired: [String]

    public init(_ opened: OpenedLockbox) {
        let payload = opened.payload
        answers = payload.answers.enumerated().map { index, answer in
            LockboxOpenedItem(id: "field.\(answer.id)", label: answer.label, kind: answer.kind,
                              hint: answer.field.hint, source: .answer(index))
        }
        extras = payload.extras.enumerated().map { index, extra in
            let label = extra.label.trimmingCharacters(in: .whitespacesAndNewlines)
            return LockboxOpenedItem(id: "extra.\(index)", label: label.isEmpty ? "Added field \(index + 1)" : label,
                                     kind: nil, hint: "", source: .extra(index))
        }
        note = payload.note.flatMap { $0.count == 0 ? nil : $0 }.map { _ in
            LockboxOpenedItem(id: "note", label: "Note", kind: nil, hint: "", source: .note)
        }
        missingRequired = payload.missingRequired.map(\.label)
    }

    public var all: [LockboxOpenedItem] { answers + extras + (note.map { [$0] } ?? []) }
    public var isEmpty: Bool { all.isEmpty }
}

extension OpenedLockbox {
    /// The value as text, for the screen or the pasteboard only. Don't keep the returned `String`.
    public func reveal(_ item: LockboxOpenedItem) -> String {
        switch item.source {
        case .answer(let index):
            guard payload.answers.indices.contains(index) else { return "" }
            return payload.answers[index].revealValue()
        case .extra(let index):
            guard payload.extras.indices.contains(index) else { return "" }
            return payload.extras[index].revealValue()
        case .note:
            return payload.note?.withUnsafeBytes { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }
}
