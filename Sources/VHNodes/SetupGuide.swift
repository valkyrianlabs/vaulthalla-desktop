import Foundation
public import VHContract
public import VHTransport

// The first-time setup guide (`setup.guide.*`, capability `setup.guide`). The server keeps the list: steps, questions,
// choices, what is recommended, what is set and where somebody stopped. Desktop only walks it, by the same rules as the
// web console (features/setup/model.ts), so a server can add a question without a new Desktop.

/// Where the guide is: a question by its id, or the page at the end.
public enum SetupGuidePlace: Hashable, Sendable {
    case question(String)
    case summary
}

extension WsModel.SetupGuide {
    public var questions: [WsModel.SetupGuideQuestion] { steps.flatMap(\.questions) }

    public func question(_ id: String) -> WsModel.SetupGuideQuestion? { questions.first { $0.id == id } }

    public func step(of place: SetupGuidePlace) -> WsModel.SetupGuideStep? {
        guard case .question(let id) = place else { return nil }
        return steps.first { $0.questions.contains { $0.id == id } }
    }

    /// The question it was left at if that is still open, else the first open one, else the summary. A guide that was
    /// finished opens with the summary: everything in one view.
    public var start: SetupGuidePlace {
        guard status != Status.finished else { return .summary }
        let open = questions.filter { !$0.answered }
        return (open.first { $0.id == question } ?? open.first).map { .question($0.id) } ?? .summary
    }

    public func place(after place: SetupGuidePlace) -> SetupGuidePlace { neighbour(of: place, by: 1) ?? .summary }
    public func place(before place: SetupGuidePlace) -> SetupGuidePlace? { neighbour(of: place, by: -1) }

    private func neighbour(of place: SetupGuidePlace, by offset: Int) -> SetupGuidePlace? {
        let places = questions.map { SetupGuidePlace.question($0.id) } + [.summary]
        guard let index = places.firstIndex(of: place), places.indices.contains(index + offset) else { return nil }
        return places[index + offset]
    }

    /// "Question 7 of 13", counted over all steps.
    public func position(of place: SetupGuidePlace) -> Int? {
        guard case .question(let id) = place else { return nil }
        return questions.firstIndex { $0.id == id }.map { $0 + 1 }
    }

    /// Whether anything is left that "Use Recommended" would answer. Backing up the keys is something to do, not a setting.
    public var canUseRecommended: Bool {
        status != Status.finished && questions.contains { !$0.answered && $0.id != SetupGuideQuestionID.keys }
    }

    /// One line for the server's Overview.
    public var overviewLine: String {
        switch open.count {
        case _ where answered == 0: "\(total) questions about this server's settings, with what is recommended."
        case _ where answered < total: "\(answered) of \(total) questions are answered."
        case 0: "Every question is answered."
        case 1: "One thing is still open: \(open[0].title)."
        default: "Still open: \(open.map(\.title).joined(separator: "; "))."
        }
    }
}

/// The questions Desktop does something of its own for. Any other is shown as the server describes it.
public enum SetupGuideQuestionID {
    public static let vault = "vault"
    public static let keys = "keys"
    public static let costWarning = "cost_warning"
}

extension WsModel.SetupGuideStep {
    public var isAnswered: Bool { questions.allSatisfy(\.answered) }
}

extension WsModel.SetupGuideQuestion {
    /// Whether the choice can be picked here. What is set already always can.
    public func isAvailable(_ choice: WsModel.SetupGuideChoice) -> Bool { choice.unavailable.isEmpty || choice.id == current }

    /// The choice the question opens with; nil when none that can be taken is known.
    public var initialChoice: String? {
        [preselected, current].first { id in choices.contains { $0.id == id && isAvailable($0) } }
    }

    /// Why nothing can be chosen here at all (a setting every vault has for itself); nil when something can.
    public var nothingToChoose: String? { choices.allSatisfy { !$0.unavailable.isEmpty } ? choices.first?.unavailable : nil }

    /// Whether Continue has something to save: an answer nobody gave yet, another choice, or another amount.
    public func needsSaving(choice: String, value: String?) -> Bool {
        nothingToChoose == nil && (!answered || choice != current || (value != nil && value != self.value))
    }

    public func asksAmount(_ choice: String?) -> Bool { id == SetupGuideQuestionID.costWarning && choice == "on" }

    /// A server without a vault: the answer creates one, so it needs a name.
    public func asksVaultName(_ choice: String?) -> Bool {
        id == SetupGuideQuestionID.vault && choice == "disk" && current.isEmpty && !answered
    }

    /// A bucket is added on the Vaults page, not by the guide.
    public func addsBucket(_ choice: String?) -> Bool {
        id == SetupGuideQuestionID.vault && choice == "bucket" && current != "bucket"
    }

    /// "10" or "12.50", more than zero: what the server takes.
    public static func isAmount(_ text: String) -> Bool {
        text.wholeMatch(of: /[0-9]{1,9}(\.[0-9]{1,2})?/) != nil && text.contains { ("1"..."9").contains($0) }
    }
}

/// What a server's pages do about its guide.
public enum SetupGuideOffer: Hashable, Sendable {
    /// Nobody has seen it: open it, once.
    case open
    /// Not finished, or new on a server that was in use before: at the top of the Overview.
    case first
    /// Finished or sent away: at the end of the Overview, for whoever wants it.
    case last

    public init(status: String) {
        typealias Status = Ws.Setup.Guide.State.Response.Status
        self = switch status {
        case Status.new: .open
        case Status.offered, Status.started, Status.later: .first
        default: .last
        }
    }
}

/// Why an answer wasn't saved.
public enum SetupGuideFailure: Hashable, Sendable {
    /// This Mac's approval key would do, and it has none on this server.
    case needsApprovalKey
    /// The Touch ID, Apple Watch or password prompt was dismissed: nothing changed.
    case cancelled
    /// Only a person in the web console can confirm this one.
    case consoleOnly
    case refused(WsError)

    public init(_ error: any Error) {
        switch error {
        case DeviceApprovalError.consoleApprovalRequired(let stepUp):
            self = stepUp.approvalKeyMayAnswer ? .needsApprovalKey : .consoleOnly
        case DeviceApprovalError.keyUnavailable:
            self = .needsApprovalKey
        case is DeviceApprovalError:
            self = .refused(.error("The approval the server asked for doesn't match this Mac, so nothing was changed."))
        case WsError.cancelled:
            self = .cancelled
        case WsError.stepUpRequired:
            self = .consoleOnly
        // Less time in the trash: files would go for good, and the approval after the question is the console's anyway.
        case WsError.needsConfirmation:
            self = .consoleOnly
        case let error as WsError:
            self = error.code == "approval_key_unavailable" ? .needsApprovalKey : .refused(error)
        default:
            self = error is CancellationError || PresenceAwareOpener.isUserCancel(error)
                ? .cancelled : .refused(.error("This Mac couldn't sign the approval, so nothing was changed."))
        }
    }
}
