import Foundation
import Testing
import VHContract
@testable import VHNodes

/// The provider credential form: which sign-in a node gets, what the setup code and the ARNs accept, which link may
/// open, and what each request carries. The node authorizes and checks with AWS; these stay on the client's decisions.
@Suite struct CredentialDraftTests {
    private static let arns = RolesAnywhereArns(
        trustAnchor: "arn:aws:rolesanywhere:us-east-1:123456789012:trust-anchor/11111111-2222-3333-4444-555555555555",
        profile: "arn:aws:rolesanywhere:us-east-1:123456789012:profile/11111111-2222-3333-4444-555555555555",
        role: "arn:aws:iam::123456789012:role/vaulthalla")

    private static func key(provider: String = "AWS", roles: WsModel.RolesAnywhere? = nil, auth: String? = nil)
        -> WsModel.APIKey
    {
        WsModel.APIKey(apiKeyID: 7, userID: 1, name: "archive", createdAt: "2026-12-01T00:00:00Z", provider: provider,
                       auth: auth ?? (roles == nil ? nil : "roles_anywhere"), rolesAnywhere: roles,
                       accessKey: roles == nil ? "AKIAEXAMPLE" : "", region: "us-east-1",
                       endpoint: "https://s3.us-east-1.amazonaws.com", adminEnabled: false, hasProviderToken: false)
    }

    private static func json<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    private static let sentArns: JSONValue = [
        "trust_anchor_arn": .string(arns.trustAnchor), "profile_arn": .string(arns.profile),
        "role_arn": .string(arns.role), "certificate_source": "managed",
    ]

    // MARK: ARNs, setup code, link

    @Test func aSetupCodeIsAnyTextThatNamesTheThreeArnsOnce() {
        let a = Self.arns
        let code = "\(a.trustAnchor),\(a.profile),\(a.role)"
        #expect(RolesAnywhereArns(setupCode: code) == a)
        #expect(RolesAnywhereArns(setupCode: " \(code)\n") == a)
        #expect(RolesAnywhereArns(setupCode: "\(a.role),\(a.trustAnchor),\(a.profile)") == a)
        #expect(RolesAnywhereArns(setupCode: "\(code) \(a.role)") == a)
        #expect(RolesAnywhereArns(
            setupCode: "vh api-key create 'x' --trust-anchor \(a.trustAnchor) --profile \(a.profile) --role \(a.role)") == a)
        // A role's name may hold a comma.
        #expect(RolesAnywhereArns(setupCode: "\(a.role),x,\(a.trustAnchor),\(a.profile)")?.role == "\(a.role),x")
        for bad in ["", "yes", "\(a.trustAnchor),\(a.profile)", "\(code),\(a.role)-other",
                    code + String(repeating: " ", count: 8192)] {
            #expect(RolesAnywhereArns(setupCode: bad) == nil)
        }
    }

    @Test func anArnInTheWrongFieldIsAProblem() {
        let a = Self.arns
        #expect(a.isValid)
        #expect(RolesAnywhereArns(trustAnchor: " \(a.trustAnchor)\n", profile: a.profile, role: a.role).isValid)
        let swapped = RolesAnywhereArns(trustAnchor: a.trustAnchor, profile: a.role, role: a.profile)
        #expect(swapped.trustAnchorProblem == nil && swapped.profileProblem != nil && swapped.roleProblem != nil)
        #expect(!RolesAnywhereArns().isValid)
    }

    @Test func onlyTheAwsConsoleOpens() {
        let real = "https://us-east-1.console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/create/review"
            + "?templateURL=https%3A%2F%2Fexample.s3.amazonaws.com%2Ft.yaml&stackName=vaulthalla-ab12&param_Certificate=MIIB%2Bw%3D%3D"
        #expect(AwsConsoleLink.url(real)?.absoluteString == real)
        for bad in ["", "http://us-east-1.console.aws.amazon.com/", "https://console.aws.amazon.com.example.com/",
                    "https://evilconsole.aws.amazon.com/", "https://example.com/#.console.aws.amazon.com",
                    "https://us-east-1.console.aws.amazon.com@example.com/", "https://x@us-east-1.console.aws.amazon.com/",
                    "https://example.com\\.console.aws.amazon.com/", "https://us-east-1.console.aws.amazon.com:8443/",
                    "file:///us-east-1.console.aws.amazon.com"] {
            #expect(AwsConsoleLink.url(bad) == nil, "\(bad)")
        }
    }

    // MARK: Which form

    @Test func aNodeWithoutTheSetupKeepsTheAccessKeyForm() throws {
        var draft = CredentialDraft()
        draft.name = "archive"
        draft.provider = "AWS"
        #expect(!draft.offersSignIn && !draft.usesRolesAnywhere && draft.needsSecret)
        #expect(!draft.endpointValid)
        draft.endpoint = "https://s3.us-east-1.amazonaws.com"
        draft.accessKey = " AKIAEXAMPLE "
        #expect(!draft.isValid(hasSecret: false) && draft.isValid(hasSecret: true))
        #expect(try Self.json(try #require(draft.add(secret: "s"))) == [
            "name": "archive", "provider": "AWS", "access_key": "AKIAEXAMPLE", "secret_access_key": "s",
            "endpoint": "https://s3.us-east-1.amazonaws.com",
        ])
    }

    @Test func rolesAnywhereIsForAwsAndTheDefaultForANewCredential() {
        var draft = CredentialDraft(rolesAnywhereAvailable: true)
        #expect(!draft.offersSignIn)
        draft.provider = "Cloudflare R2"
        #expect(!draft.offersSignIn && !draft.usesRolesAnywhere)
        draft.provider = "AWS"
        #expect(draft.usesRolesAnywhere && !draft.needsSecret)
        #expect(!CredentialDraft(editing: Self.key(), rolesAnywhereAvailable: true).usesRolesAnywhere)
        let stored = Self.arns.config(updating: nil)
        #expect(CredentialDraft(editing: Self.key(roles: stored)).usesRolesAnywhere)
    }

    // MARK: Requests

    @Test func aNewRolesAnywhereCredentialNeedsOnlyANameAndTheArns() throws {
        var draft = CredentialDraft(rolesAnywhereAvailable: true)
        draft.name = " archive "
        draft.provider = "AWS"
        draft.accessKey = "left over"
        #expect(!draft.isValid(hasSecret: true))
        draft.arns = Self.arns
        #expect(draft.isValid(hasSecret: false))
        #expect(try Self.json(try #require(draft.add(secret: "left over"))) == [
            "name": "archive", "provider": "AWS", "roles_anywhere": Self.sentArns,
        ])
        draft.endpoint = "s3.amazonaws.com"
        #expect(!draft.isValid(hasSecret: false))
    }

    @Test func convertingAnAccessKeySendsOnlyTheArns() throws {
        var draft = CredentialDraft(editing: Self.key(), rolesAnywhereAvailable: true)
        #expect(!draft.isChanged(hasSecret: false) && draft.isChanged(hasSecret: true))
        draft.signIn = .rolesAnywhere
        #expect(!draft.isValid(hasSecret: false))
        draft.arns = Self.arns
        #expect(draft.isValid(hasSecret: false) && draft.isChanged(hasSecret: false))
        #expect(try Self.json(try #require(draft.update(secret: "left over"))) == ["id": 7, "roles_anywhere": Self.sentArns])
    }

    @Test func goingBackToAnAccessKeyNeedsBothHalves() throws {
        var draft = CredentialDraft(editing: Self.key(roles: Self.arns.config(updating: nil)))
        #expect(draft.isValid(hasSecret: false) && !draft.isChanged(hasSecret: false))
        draft.signIn = .accessKey
        draft.accessKey = "AKIANEW"
        #expect(draft.needsSecret && !draft.isValid(hasSecret: false) && draft.isValid(hasSecret: true))
        #expect(try Self.json(try #require(draft.update(secret: "s"))) == [
            "id": 7, "access_key": "AKIANEW", "secret_access_key": "s",
        ])
    }

    @Test func editingTheArnsKeepsTheCertificateFilesAndDropsTheSubject() throws {
        var stored = Self.arns.config(updating: nil)
        stored.durationSeconds = .value(3600)
        stored.certificateSource = "files"
        stored.certificatePath = .value("/etc/pki/vh.pem")
        stored.subject = .value("vaulthalla-abc")
        var draft = CredentialDraft(editing: Self.key(roles: stored))
        draft.arns.role = " arn:aws:iam::123456789012:role/other "
        let sent = try #require(draft.update(secret: "")?.rolesAnywhere?.wrapped)
        #expect(sent.roleArn == "arn:aws:iam::123456789012:role/other")
        #expect(sent.durationSeconds == .value(3600) && sent.certificateSource == "files")
        #expect(sent.certificatePath == .value("/etc/pki/vh.pem") && sent.subject == nil)
    }

    @Test func theSetupNamesANewCredentialAndItsBucketOrTheStoredOne() throws {
        var draft = CredentialDraft(rolesAnywhereAvailable: true)
        draft.provider = "AWS"
        #expect(draft.setupMissing == "Give the credential a name first.")
        draft.name = "archive"
        #expect(draft.setupMissing == "Name the bucket first.")
        draft.bucket = " my-bucket "
        draft.createBucket = true
        draft.region = "auto"
        #expect(draft.setupMissing == nil)
        #expect(try Self.json(draft.setup) == ["name": "archive", "bucket": "my-bucket", "create_bucket": true])

        var editing = CredentialDraft(editing: Self.key(), rolesAnywhereAvailable: true)
        editing.createBucket = true
        #expect(editing.setupMissing == nil)
        #expect(try Self.json(editing.setup) == ["id": 7, "region": "us-east-1"])
    }
}
