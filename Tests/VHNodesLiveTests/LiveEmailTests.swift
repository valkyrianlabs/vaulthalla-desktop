import Foundation
import Testing
import VHContract
import VHCore
import VHIdentity
@testable import VHNodes
import VHTransport

/// A node's email settings against a live daemon (`email.*`, `aws.setup`; design/interop-testing.md): what Desktop sends
/// is what the server keeps, and a provider's refusal reaches the person in words. Skipped unless `VH_LIVE_NODE` and
/// `VH_LIVE_MAIL` are set: `VH_LIVE_MAIL` is `tools/interop/mail-provider.py` as the daemon reaches it. It sends nothing.
/// Never point it at a real provider.
@Suite(.enabled(if: LiveNode.isConfigured && LiveNode.mailProvider != nil,
                "set VH_LIVE_NODE=<host:port> and VH_LIVE_MAIL=<url of tools/interop/mail-provider.py> to run against a live daemon"),
       .serialized, .timeLimit(.minutes(3)))
struct LiveEmailTests {
    private static func withSession(_ body: (NodeSession) async throws -> Void) async throws {
        let endpoint = try LiveNode.requireEndpoint()
        let mail = try #require(LiveNode.mailProvider)
        try await LiveNode.vh(["email", "set", "ses-endpoint", mail], admin: true)
        try await LiveNode.vh(["email", "set", "resend-endpoint", "\(mail)/emails"], admin: true)
        try await LiveKeychain.withKeys { keys in
            let paired = try await LiveLink.pair(keys, tag: "live-email", name: "email", endpoint: endpoint,
                                                 run: LiveNode.runDirectory, approvalKey: SoftwareApprovalKey())
            let session = NodeSession(node: paired.node, keys: keys, configuration: .init())
            let events = Recorder(session.events)
            await session.start()
            try #require(await events.first(within: .seconds(20)) { $0.status == .online } != nil)
            try await body(session)
            await session.stop()
            try await LiveNode.vh(["device", "revoke", paired.deviceID], admin: true)
        }
    }

    private static func settings(_ session: NodeSession) async throws -> Ws.Email.Config.Get.Response {
        try await session.send(Ws.Email.Config.Get.self, payload: .init())
    }

    /// Sends a test and returns why it wasn't sent; nil when it was.
    private static func test(_ session: NodeSession, to: String) async throws -> EmailTestProblem? {
        do {
            let answer = try await session.send(Ws.Email.Test.Send.self, payload: .init(to: to, dryRun: false))
            #expect(answer.status == "sent")
            return nil
        } catch {
            return EmailTestProblem(error, settings: try await settings(session).email, to: to)
        }
    }

    /// Worth: the whole way on a server that takes changes from a Mac, and on one that doesn't, the plain answer with
    /// nothing changed.
    @Test func emailIsSetUpAndTestedFromTheMac() async throws {
        try await Self.withSession { session in
            let takesChanges = await session.supports(capability: .emailSettings) == .yes
            if takesChanges {
                // An earlier run leaves its recipients behind.
                _ = try await session.send(Ws.Email.Config.Update.self, payload: .init(operatorEmails: .init(
                    recipients: .init(alerts: [], weekly: [], security: []), securityAlerts: .init(enabled: true))))
            }
            let before = try await Self.settings(session)
            var draft = EmailDraft(before, rolesAnywhereAvailable: await session.supports(command: .awsSetup) == .yes)
            draft.provider = .resend
            draft.enabled = true
            draft.name = "Live test"
            draft.address = "vaulthalla@mail.test"
            draft.firstRecipient = "ops@mail.test"
            var key = EmailKey()
            key.resend = "bad"
            #expect(draft.isValid(key))
            let first = await EmailCommands(session).save(draft.change(key))

            guard takesChanges else {
                print("[live] this server takes email settings in its web console only")
                #expect(first == .needsConsole)
                #expect(try await Self.settings(session) == before)
                return
            }
            #expect(first == .saved)
            var now = try await Self.settings(session)
            #expect(EmailStatus(now) == .on(.resend) && now.email.from == "Live test <vaulthalla@mail.test>")
            #expect(now.operatorEmails.enabled && now.operatorEmails.recipients.alerts == ["ops@mail.test"])
            #expect(EmailDraft(now, rolesAnywhereAvailable: true).change(EmailKey()).isEmpty)

            // Resend: a key it refuses, a good one, and a domain it doesn't know.
            #expect(try await Self.test(session, to: "ops@mail.test")?.title == "Resend doesn't accept the API key")
            key.resend = "good"
            #expect(await EmailCommands(session).save(EmailDraft(now, rolesAnywhereAvailable: true).change(key)) == .saved)
            #expect(try await Self.test(session, to: "ops@mail.test") == nil)
            draft = EmailDraft(now, rolesAnywhereAvailable: true)
            draft.address = "vaulthalla@unverified.test"
            #expect(await EmailCommands(session).save(draft.change(EmailKey())) == .saved)
            #expect(try await Self.test(session, to: "ops@mail.test")?.title.contains("isn't verified in Resend") == true)

            // Amazon SES with a (made-up) key: an unverified sender, then the sandbox, then through.
            draft = EmailDraft(try await Self.settings(session), rolesAnywhereAvailable: true)
            draft.provider = .ses
            draft.signIn = .accessKey
            key = EmailKey()
            (key.accessKeyID, key.secretAccessKey) = ("AKIAMADEUP", "made-up")
            #expect(await EmailCommands(session).save(draft.change(key)) == .saved)
            let sender = try await Self.test(session, to: "ops@mail.test")
            #expect(sender?.title == "vaulthalla@unverified.test isn't verified in Amazon SES", "\(String(describing: sender))")
            draft = EmailDraft(try await Self.settings(session), rolesAnywhereAvailable: true)
            draft.address = "vaulthalla@mail.test"
            #expect(await EmailCommands(session).save(draft.change(EmailKey())) == .saved)
            let sandbox = try await Self.test(session, to: "ops@sandbox.test")
            #expect(sandbox?.title.contains("sandbox") == true && sandbox?.reason.contains("ops@sandbox.test") == true)
            #expect(try await Self.test(session, to: "ops@mail.test") == nil)

            // The setup in AWS for email, and the role it would give. The test instance asks AWS nothing.
            draft = EmailDraft(try await Self.settings(session), rolesAnywhereAvailable: true)
            let setup = try await session.send(Ws.Aws.Setup.self, payload: draft.setup)
            #expect(setup.consoleURL.flatMap(AwsConsoleLink.url) != nil && setup.commands.contains("ses:SendEmail"))
            draft.signIn = .rolesAnywhere
            draft.arns = try #require(RolesAnywhereArns(setupCode: "arn:aws:rolesanywhere:us-east-1:123456789012:trust-anchor/"
                + "11111111-2222-3333-4444-555555555555,arn:aws:rolesanywhere:us-east-1:123456789012:profile/"
                + "11111111-2222-3333-4444-555555555555,arn:aws:iam::123456789012:role/vaulthalla-live"))
            #expect(await EmailCommands(session).save(draft.change(EmailKey())) == .saved)
            now = try await Self.settings(session)
            #expect(now.email.ses.auth == "roles_anywhere" && !now.secrets.sesAccessKeyID && EmailStatus(now) == .on(.ses))
            #expect(EmailDraft(now, rolesAnywhereAvailable: true).change(EmailKey()).isEmpty)

            // Who gets what, and what was sent.
            var people = EmailRecipients(now.operatorEmails)
            #expect(people.add("night@mail.test") == nil)
            people.set(.weekly, false, for: "night@mail.test")
            people.sent.remove(.security)
            #expect(await EmailCommands(session).save(.init(settings: .init(operatorEmails: people.patch))) == .saved)
            now = try await Self.settings(session)
            #expect(now.operatorEmails.recipients.alerts == ["ops@mail.test", "night@mail.test"])
            #expect(now.operatorEmails.recipients.weekly == ["ops@mail.test"] && !now.operatorEmails.securityAlerts.enabled)
            #expect(EmailRecipients(now.operatorEmails).patch == nil)
            let history = try await session.send(Ws.Email.History.self, payload: .init(limit: 20)).history
            #expect(Set(history.map(\.status)).isSuperset(of: ["sent", "failed"]))

            // Switched off again, a test says so.
            draft = EmailDraft(now, rolesAnywhereAvailable: true)
            draft.enabled = false
            #expect(await EmailCommands(session).save(draft.change(EmailKey())) == .saved)
            #expect(try await Self.test(session, to: "ops@mail.test")?.title == "Email is switched off on this server")
        }
    }
}
