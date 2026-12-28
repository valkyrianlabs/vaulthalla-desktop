import Foundation
import Testing
import VHContract
import VHTransport
@testable import VHNodes

/// Walking a server's setup guide: where it opens, what Continue saves, and what a refusal means. The list is the
/// server's, so nothing here depends on which questions there are.
@Suite struct SetupGuideTests {
    private func question(_ id: String, answered: Bool = false, current: String = "a", preselected: String = "a",
                          value: String? = nil, unavailable: [String: String] = [:]) -> WsModel.SetupGuideQuestion {
        .init(id: id, name: id, title: id, text: "", keepInMind: "", applies: "", keys: [],
              choices: ["a", "b"].map { .init(id: $0, title: $0, text: "", unavailable: unavailable[$0] ?? "") },
              recommended: "a", current: current, preselected: preselected, answer: "", answered: answered, value: value)
    }

    private func guide(_ steps: [[WsModel.SetupGuideQuestion]], status: String = "started", at: String? = nil,
                       open: [WsModel.SetupGuide.OpenItem] = []) -> WsModel.SetupGuide {
        let questions = steps.flatMap(\.self)
        return .init(status: status, question: at,
                     steps: steps.enumerated().map { .init(id: "s\($0.offset)", title: "", facts: [], questions: $0.element) },
                     facts: [], open: open, answered: Int64(questions.count { $0.answered }), total: Int64(questions.count))
    }

    @Test func goesOnWhereItWasLeft() {
        let steps = [[question("one", answered: true), question("two")], [question("three")]]
        #expect(guide(steps).start == .question("two"))
        #expect(guide(steps, at: "three").start == .question("three"))
        // Left at a question that somebody answered since: the first open one.
        #expect(guide(steps, at: "one").start == .question("two"))
        #expect(guide(steps, status: "finished").start == .summary)
        #expect(guide([[question("one", answered: true)]]).start == .summary)
    }

    @Test func walksOverStepsToTheSummary() {
        let guide = guide([[question("one")], [question("two")]])
        #expect(guide.place(after: .question("one")) == .question("two"))
        #expect(guide.place(after: .question("two")) == .summary)
        #expect(guide.place(before: .question("one")) == nil)
        #expect(guide.place(before: .summary) == .question("two"))
        #expect(guide.step(of: .question("two"))?.id == "s1")
        #expect(guide.position(of: .question("two")) == 2)
        #expect(guide.position(of: .summary) == nil)
    }

    @Test func savesOnlyWhatIsNew() {
        #expect(question("q").needsSaving(choice: "a", value: nil))
        #expect(!question("q", answered: true).needsSaving(choice: "a", value: nil))
        #expect(question("q", answered: true).needsSaving(choice: "b", value: nil))
        #expect(question("q", answered: true, value: "10").needsSaving(choice: "a", value: "12"))
        #expect(!question("q", answered: true, value: "10").needsSaving(choice: "a", value: "10"))
        #expect(!question("q", unavailable: ["a": "no", "b": "no"]).needsSaving(choice: "a", value: nil))
    }

    @Test func opensWithAChoiceThatCanBeTaken() {
        #expect(question("q", current: "", preselected: "b").initialChoice == "b")
        #expect(question("q", current: "a", preselected: "b", unavailable: ["b": "no"]).initialChoice == "a")
        // What is set stays choosable, even where it couldn't be chosen anew.
        #expect(question("q", current: "a", preselected: "a", unavailable: ["a": "no"]).initialChoice == "a")
        #expect(question("q", current: "", preselected: "").initialChoice == nil)
        #expect(question("q", unavailable: ["a": "why", "b": "why"]).nothingToChoose == "why")
        #expect(question("q", unavailable: ["a": "why"]).nothingToChoose == nil)
    }

    @Test(arguments: [("10", true), ("12.50", true), ("0.5", true), ("0", false), ("0.00", false), ("", false), ("1,50", false),
                      ("-1", false), ("1.234", false), ("1e3", false), ("٣", false)])
    func amounts(_ text: String, _ good: Bool) {
        #expect(WsModel.SetupGuideQuestion.isAmount(text) == good)
    }

    @Test func aValueTheGuideDoesNotOfferStays() {
        let own = question("q", answered: true, current: "", preselected: "")
        #expect(own.initialChoice == nil)
        #expect(!own.needsSaving(choice: "", value: nil))
        #expect(own.needsSaving(choice: "a", value: nil))
    }

    @Test func recommendedLeavesTheKeysToThePerson() {
        #expect(guide([[question("idle"), question("keys")]]).canUseRecommended)
        #expect(!guide([[question("idle", answered: true), question("keys")]]).canUseRecommended)
        #expect(!guide([[question("idle")]], status: "finished").canUseRecommended)
    }

    @Test func opensByItselfOnlyWhenNobodyHasSeenIt() {
        #expect(SetupGuideOffer(status: "new") == .open)
        for status in ["offered", "started", "later"] { #expect(SetupGuideOffer(status: status) == .first) }
        for status in ["dismissed", "finished", "something-newer"] { #expect(SetupGuideOffer(status: status) == .last) }
    }

    @Test func aRefusalSaysWhoCanDoIt() {
        let settings = WsStepUp(family: "settings", target: nil, methods: ["console_approval"])
        let port = WsStepUp(family: "device.trust", target: "device.remote", methods: ["device_approval", "console_approval"])
        #expect(SetupGuideFailure(DeviceApprovalError.consoleApprovalRequired(settings)) == .consoleOnly)
        #expect(SetupGuideFailure(DeviceApprovalError.consoleApprovalRequired(port)) == .needsApprovalKey)
        #expect(SetupGuideFailure(WsError.needsConfirmation(code: "trash_keep_less", message: "")) == .consoleOnly)
        #expect(SetupGuideFailure(CancellationError()) == .cancelled)
        #expect(SetupGuideFailure(WsError.denied("no")) == .refused(.denied("no")))
    }

    @Test func theOverviewNamesWhatIsOpen() {
        let done = [[question("one", answered: true)]]
        #expect(guide(done).overviewLine == "Every question is answered.")
        #expect(guide(done, open: [.init(id: "keys", title: "Your keys aren’t backed up", text: "")]).overviewLine
                == "One thing is still open: Your keys aren’t backed up.")
    }
}
