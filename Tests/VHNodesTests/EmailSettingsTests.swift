import Foundation
import Testing
import VHContract
@testable import VHNodes
@testable import VHTransport

/// A node's email settings: what a save sends, whose approval it needs, and what a failed test means. The server and the
/// provider decide; what is checked here is that nothing is sent that nobody changed, and that the reason isn't lost.
@MainActor
@Suite struct EmailSettingsTests {
    nonisolated static let role = WsModel.RolesAnywhere(
        trustAnchorArn: "arn:aws:rolesanywhere:us-east-1:123456789012:trust-anchor/a",
        profileArn: "arn:aws:rolesanywhere:us-east-1:123456789012:profile/b",
        roleArn: "arn:aws:iam::123456789012:role/vaulthalla-email", certificateSource: "managed")

    nonisolated static func settings(provider: String = "none", enabled: Bool = false, from: String = "Vaulthalla <ops@example.com>",
                                     auth: String? = "access_key", role: WsModel.RolesAnywhere? = nil,
                                     resendKey: Bool = false, sesKey: Bool = false, alerts: [String] = [],
                                     weekly: [String] = [], security: [String] = []) -> Ws.Email.Config.Get.Response {
        .init(email: .init(enabled: enabled, provider: provider, from: from,
                           resend: .init(endpoint: "https://api.resend.com/emails"),
                           ses: .init(region: "us-east-1", auth: auth, rolesAnywhere: role.map { .value($0) } ?? .null)),
              operatorEmails: .init(
                  enabled: true, recipients: .init(alerts: alerts, weekly: weekly, security: security),
                  alerting: .init(enabled: true, minSeverity: "warning", dedupeWindowMinutes: 60, repeatAfterHours: 24,
                                  sendRecovery: true, healthPollSeconds: 60),
                  weeklyDigest: .init(enabled: true, weekday: "monday", hourLocal: 8, timezone: "UTC"),
                  securityAlerts: .init(enabled: true, adminRoleChanges: true)),
              secrets: .init(available: true, resendAPIKey: resendKey, sesAccessKeyID: sesKey, sesSecretAccessKey: sesKey))
    }

    nonisolated static func json(_ value: some Encodable) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    // MARK: Setting it up

    /// Worth: the first setup is one save, so one approval: provider, sender, role and the first address together.
    @Test func theFirstSetupIsOneChangeWithRolesAnywhere() throws {
        var draft = EmailDraft(Self.settings(), rolesAnywhereAvailable: true)
        #expect(draft.isFirstSetup && draft.provider == .ses && draft.usesRolesAnywhere && draft.enabled)
        #expect(draft.name == "Vaulthalla" && draft.address.isEmpty && draft.asksFirstRecipient)
        #expect(!draft.isValid(EmailKey()))
        #expect(try Self.json(draft.setup) == ["email": true, "region": "us-east-1"])

        draft.address = " ops@larson.test "
        draft.firstRecipient = "me@larson.test"
        draft.arns = RolesAnywhereArns(Self.role)
        #expect(draft.isValid(EmailKey()))
        let change = draft.change(EmailKey())
        #expect(change.key == nil)
        #expect(try Self.json(change.settings) == [
            "email": ["enabled": true, "provider": "ses", "from": "Vaulthalla <ops@larson.test>",
                      "ses": ["auth": "roles_anywhere",
                              "roles_anywhere": ["trust_anchor_arn": .string(Self.role.trustAnchorArn),
                                                 "profile_arn": .string(Self.role.profileArn),
                                                 "role_arn": .string(Self.role.roleArn), "certificate_source": "managed"]]],
            "operator_emails": ["recipients": ["alerts": ["me@larson.test"], "weekly": ["me@larson.test"],
                                               "security": ["me@larson.test"]]],
        ])
    }

    /// Worth: opening the sheet and saving nothing sends nothing, whatever the server holds.
    @Test func whatWasNotChangedIsNotSent() {
        for stored in [Self.settings(provider: "ses", enabled: true, from: "ops@larson.test", auth: "roles_anywhere",
                                     role: Self.role, alerts: ["a@b.test"]),
                       Self.settings(provider: "ses", enabled: false, from: "Home Lab <ops@larson.test>", sesKey: true,
                                     alerts: ["a@b.test"]),
                       Self.settings(provider: "resend", enabled: true, from: "ops@larson.test", resendKey: true,
                                     alerts: ["a@b.test"])] {
            let draft = EmailDraft(stored, rolesAnywhereAvailable: true)
            #expect(draft.change(EmailKey()).isEmpty && draft.isValid(EmailKey()))
            #expect(EmailRecipients(stored.operatorEmails).patch == nil)
        }
    }

    /// Worth: an access key is never what a person lands on, unless SES uses one already or the server has nothing better.
    @Test func anAccessKeyHasToBeChosen() throws {
        #expect(EmailDraft(Self.settings(provider: "ses", sesKey: true), rolesAnywhereAvailable: true).signIn == .accessKey)
        #expect(EmailDraft(Self.settings(provider: "ses"), rolesAnywhereAvailable: true).usesRolesAnywhere)

        var old = EmailDraft(Self.settings(auth: nil), rolesAnywhereAvailable: false)
        old.address = "ops@larson.test"
        #expect(!old.offersSignIn && !old.isValid(EmailKey()))
        var key = EmailKey()
        key.accessKeyID = "AKIAEXAMPLE"
        #expect(!old.isValid(key))
        key.secretAccessKey = "typed"
        #expect(old.isValid(key))
        #expect(try Self.json(old.change(key).key) == ["provider": "ses", "access_key_id": "AKIAEXAMPLE", "secret_access_key": "typed"])
        // Nothing about Roles Anywhere to a server that doesn't have it.
        #expect(old.change(key).settings?.email?.ses == nil)
    }

    @Test func switchingHowSesSignsIn() throws {
        var toKey = EmailDraft(Self.settings(provider: "ses", enabled: true, from: "ops@larson.test", auth: "roles_anywhere",
                                             role: Self.role, alerts: ["a@b.test"]), rolesAnywhereAvailable: true)
        toKey.signIn = .accessKey
        #expect(!toKey.isValid(EmailKey()))
        #expect(try Self.json(toKey.change(EmailKey()).settings)
            == ["email": ["ses": ["auth": "access_key", "roles_anywhere": .null]]])

        var toRole = EmailDraft(Self.settings(provider: "ses", enabled: true, from: "ops@larson.test", sesKey: true,
                                              alerts: ["a@b.test"]), rolesAnywhereAvailable: true)
        toRole.signIn = .rolesAnywhere
        toRole.arns = RolesAnywhereArns(Self.role)
        // A key typed before the choice changed isn't sent.
        var key = EmailKey()
        key.accessKeyID = "AKIAEXAMPLE"
        #expect(toRole.change(key).key == nil)
        #expect(toRole.change(key).settings?.email?.ses?.auth == "roles_anywhere")
    }

    @Test func resendTakesItsKeyOnce() throws {
        var draft = EmailDraft(Self.settings(), rolesAnywhereAvailable: true)
        draft.provider = .resend
        draft.address = "ops@larson.test"
        #expect(!draft.isValid(EmailKey()))
        var key = EmailKey()
        key.resend = " re_typed "
        #expect(draft.isValid(key))
        #expect(try Self.json(draft.change(key).key) == ["provider": "resend", "api_key": "re_typed"])
        #expect(draft.change(key).settings?.email?.ses == nil)
        // A new key alone changes no setting.
        let stored = EmailDraft(Self.settings(provider: "resend", enabled: true, from: "ops@larson.test", resendKey: true,
                                              alerts: ["a@b.test"]), rolesAnywhereAvailable: true)
        #expect(stored.change(key).settings == nil && stored.change(key).key != nil)
    }

    @Test func fieldsSayWhatIsWrong() {
        var draft = EmailDraft(Self.settings(), rolesAnywhereAvailable: true)
        draft.address = "ops@larson"
        draft.replyTo = "not an address"
        draft.consoleURL = "vault.larson.test"
        draft.region = "Virginia"
        #expect(draft.addressProblem != nil && draft.replyToProblem != nil && draft.consoleURLProblem != nil)
        #expect(draft.regionProblem != nil && draft.setupMissing != nil)
        draft.name = "Larson, Cooper"
        #expect(draft.nameProblem != nil)
        draft.name = "Büro"
        #expect(draft.nameProblem != nil)
        draft.provider = .resend
        #expect(draft.nameProblem == nil)
        // Emptied optional fields are cleared, not sent as "".
        var stored = Self.settings(provider: "resend", enabled: true, from: "ops@larson.test", resendKey: true, alerts: ["a@b.test"])
        stored.email.replyTo = "me@larson.test"
        stored.email.baseURL = "https://vault.larson.test"
        var cleared = EmailDraft(stored, rolesAnywhereAvailable: true)
        cleared.replyTo = ""
        cleared.consoleURL = " "
        #expect(cleared.change(EmailKey()).settings?.email == .init(replyTo: .null, baseURL: .null))
    }

    // MARK: Who gets what

    @Test func recipientsAreOneListAndSentByKind() throws {
        let stored = Self.settings(alerts: ["ops@larson.test", "me@larson.test"], weekly: ["me@larson.test"],
                                   security: ["Me@larson.test"]).operatorEmails
        var list = EmailRecipients(stored)
        #expect(list.rows.map(\.address) == ["ops@larson.test", "me@larson.test"])
        #expect(list.rows[1].kinds == [.alerts, .weekly, .security])

        #expect(list.add("ME@larson.test") != nil && list.add("nobody") != nil)
        #expect(list.add("night@larson.test") == nil)
        list.set(.weekly, false, for: "night@larson.test")
        list.set(.security, false, for: "night@larson.test")
        list.sent.remove(.weekly)
        // Security's own spelling of the address differs only in case, so that list is written once as shown.
        #expect(list.patch?.recipients?.alerts == ["ops@larson.test", "me@larson.test", "night@larson.test"])
        #expect(list.patch?.recipients?.weekly == nil)
        #expect(list.patch?.weeklyDigest == .init(enabled: false) && list.patch?.alerting == nil)
        list.remove("night@larson.test")
        #expect(list.patch?.recipients?.alerts == nil)
    }

    // MARK: Saving

    private static var change: EmailChange {
        .init(settings: .init(email: .init(enabled: true)), key: .init(provider: .resend, apiKey: "re_typed"))
    }

    private func node(update: ScriptedNode.Reply? = nil, key: ScriptedNode.Reply? = nil) throws -> ScriptedNode {
        let node = ScriptedNode()
        let saved = try Self.json(Self.settings(provider: "ses"))
        node.answer("email.config.update") { _ in update ?? .ok(saved) }
        node.answer("email.provider.secret.set") { _ in
            key ?? .ok(["secrets": ["available": true, "resend_api_key": true, "ses_access_key_id": false,
                                    "ses_secret_access_key": false]])
        }
        return node
    }

    /// Worth: "nothing was changed" has to be true, the key included, and a half-saved change has to say so.
    @Test func theKeyIsStoredOnlyOnceTheSettingsAre() async throws {
        let taking = try node()
        #expect(await EmailCommands(taking).save(Self.change) == .saved)
        #expect(taking.count(of: "email.config.update") == 1 && taking.count(of: "email.provider.secret.set") == 1)

        let refusal = WsError.invalid("email.from: invalid email address")
        let refusing = try node(update: .fail(refusal))
        #expect(await EmailCommands(refusing).save(Self.change) == .refused(refusal))
        #expect(refusing.count(of: "email.provider.secret.set") == 0)

        let broken = WsError.error("secrets manager is unavailable")
        #expect(await EmailCommands(try node(key: .fail(broken))).save(Self.change) == .keyRefused(broken))
        #expect(await EmailCommands(try node(key: .fail(broken))).save(.init(key: Self.change.key)) == .refused(broken))
    }

    /// Worth: the server's own sentence asks to "approve it on this device", which this Mac can't do for settings.
    @Test func aServerThatWantsItsConsoleIsSaidPlainly() async throws {
        let node = try node(update: .fail(.stepUpRequired(
            WsStepUp(family: "settings", target: nil, methods: ["console_approval"]), message: "approve it on this device")))
        #expect(await EmailCommands(node).save(Self.change) == .needsConsole)
        #expect(node.count(of: "email.provider.secret.set") == 0)
        #expect(EmailStatus.consolePage("https://vault.larson.test/")?.absoluteString == "https://vault.larson.test/notifications")
        #expect(EmailStatus.consolePage("file:///etc") == nil && EmailStatus.consolePage(nil) == nil)
    }

    // MARK: The test email

    private static func problem(_ words: String, provider: String = "ses", to: String = "me@larson.test") -> EmailTestProblem {
        EmailTestProblem(.error("provider \(provider) failed \(words)"),
                         settings: settings(provider: provider, enabled: true, from: "Vaulthalla <ops@larson.test>").email, to: to)
    }

    /// Worth: SES says the same sentence for an unverified sender and for an account in the sandbox. Which of them it is
    /// shows only in the addresses it lists.
    @Test func theSandboxIsToldFromAnUnverifiedSender() {
        let start = "(HTTP 400): Email address is not verified. The following identities failed the check in region US-EAST-1: "
        let sender = Self.problem(start + "Vaulthalla <ops@larson.test>, ops@larson.test")
        #expect(sender.title == "ops@larson.test isn't verified in Amazon SES")
        #expect(sender.links.map(\.url.absoluteString) == ["https://us-east-1.console.aws.amazon.com/ses/home?region=us-east-1#/identities"])

        let sandbox = Self.problem(start + "me@larson.test")
        #expect(sandbox.title.contains("sandbox") && sandbox.advice?.contains("ops@larson.test") == false)
        #expect(sandbox.links.first?.url.absoluteString == "https://us-east-1.console.aws.amazon.com/ses/home?region=us-east-1#/account")

        let both = Self.problem(start + "ops@larson.test, me@larson.test")
        #expect(both.title.contains("sandbox") && both.advice?.contains("ops@larson.test") == true)
        // Sending to oneself says nothing about the sandbox.
        #expect(Self.problem(start + "ops@larson.test", to: "ops@larson.test").title.contains("isn't verified"))
        #expect([sender, sandbox, both].allSatisfy { $0.reason.contains("failed the check in region US-EAST-1") })
    }

    @Test(arguments: [
        ("resend", "(HTTP 403): The larson.test domain is not verified. Please, add and verify your domain", "isn't verified in Resend"),
        ("resend", "(HTTP 403): You can only send testing emails to your own email address (me@x.test).", "only to your own address"),
        ("resend", "(HTTP 401): API key is invalid", "doesn't accept the API key"),
        ("resend", "(HTTP 429): You have exceeded your daily email sending quota.", "reached its limit"),
        ("resend", ": missing Resend API key secret", "has no key for Resend"),
        ("ses", ": missing SES access key secret", "has no key for Amazon SES"),
        ("ses", "(HTTP 403): The security token included in the request is invalid.", "doesn't accept the access key"),
        ("ses", "(HTTP 403): User: arn:aws:sts::1:assumed-role/x is not authorized to perform: ses:SendEmail", "doesn't let this sign-in send"),
        ("ses", ": no AWS session for SES email: Untrusted certificate", "didn't let the server sign in"),
        ("ses", ": Could not resolve host: email.us-east-1.amazonaws.com", "couldn't reach the provider"),
    ])
    func theReasonIsPutIntoWords(provider: String, words: String, title: String) {
        let problem = Self.problem(words, provider: provider)
        #expect(problem.title.contains(title), "\(problem.title)")
        #expect(problem.advice != nil && problem.reason.hasSuffix(words))
    }

    @Test func anUnknownReasonStaysTheProvidersOwn() {
        let problem = Self.problem("(HTTP 418): something new")
        #expect(problem.advice == nil && problem.links.isEmpty && problem.reason.contains("something new"))
        let off = EmailTestProblem(.conflict("email.enabled is false"), settings: Self.settings().email, to: "a@b.test")
        #expect(off.title.contains("switched off"))
    }

    @Test func thePageSaysWhetherMailCanGoOut() {
        #expect(EmailStatus(Self.settings()) == .notSetUp)
        #expect(EmailStatus(Self.settings(provider: "ses", enabled: true)) == .needsKey(.ses))
        #expect(EmailStatus(Self.settings(provider: "ses", enabled: true, auth: "roles_anywhere", role: Self.role)) == .on(.ses))
        #expect(EmailStatus(Self.settings(provider: "resend", resendKey: true)) == .off(.resend))
        #expect(EmailStatus(Self.settings(provider: "postmark", enabled: true)).label == "On")
    }
}
