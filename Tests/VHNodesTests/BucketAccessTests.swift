import Foundation
import Testing
import VHContract
import VHTransport
@testable import VHNodes

/// A credential that doesn't get to the bucket chosen for it: which refusals are that, and what is offered instead. AWS
/// decides who gets in; what is checked here is that the way out names the right role and bucket and takes nothing away.
@Suite struct BucketAccessTests {
    private static func key(role: String? = "arn:aws:iam::123456789012:role/vaulthalla-0123456789ab-Role-1A2B3C",
                            region: String = "us-west-2", provider: String = "AWS", id: Int64 = 3) -> WsModel.APIKey {
        WsModel.APIKey(
            apiKeyID: id, userID: 1, name: "family-memories", createdAt: "2026-12-01T00:00:00Z", provider: provider,
            auth: role == nil ? "access_key" : "roles_anywhere",
            rolesAnywhere: role.map { .init(trustAnchorArn: "", profileArn: "", roleArn: $0, certificateSource: "managed") },
            accessKey: role == nil ? "AKIAEXAMPLE" : "", region: region, endpoint: "https://s3.us-west-2.amazonaws.com",
            adminEnabled: false, hasProviderToken: false)
    }

    /// The server's sentence around AWS's answer (`RemoteAttach.cpp`, `s3/version.cpp`).
    private static func listing(_ answer: String) -> WsError {
        .refused(code: "bucket_listing_failed", message: "vault 'Pictures' can't attach a remote now: the bucket could "
            + "not be listed completely, so it can't be shown to be empty: ListObjectVersions failed for pictures prefix '' (\(answer))")
    }

    /// Worth: AWS's "Access Denied" says nothing about why. With a role it is nearly always the policy for one bucket,
    /// and only that case is told so: a wrong clock or key, or an access key's own policy, needs other advice.
    @Test func onlyARoleWithoutTheBucketIsToldSo() throws {
        let denied = try #require(BucketAccessProblem(Self.listing("HTTP 403 AccessDenied: Access Denied"),
                                                      bucket: "pictures", credential: Self.key()))
        #expect(denied.reason == .denied && denied.grant?.createsBucket == false)
        #expect(denied.title.contains("family-memories"))
        #expect(denied.replacement == CredentialSeed(bucket: "pictures", region: "us-west-2"))

        for other in ["HTTP 403 SignatureDoesNotMatch: …", "HTTP 403 RequestTimeTooSkewed: …", "transport: timed out"] {
            #expect(BucketAccessProblem(Self.listing(other), bucket: "pictures", credential: Self.key()) == nil)
        }
        let refused = Self.listing("HTTP 403 AccessDenied: Access Denied")
        #expect(BucketAccessProblem(refused, bucket: "pictures", credential: Self.key(role: nil)) == nil)
        #expect(BucketAccessProblem(refused, bucket: "pictures", credential: nil) == nil)
        #expect(BucketAccessProblem(.refused(code: "bucket_not_empty", message: "AccessDenied"), bucket: "pictures",
                                    credential: Self.key()) == nil)
    }

    /// Worth: a name that doesn't exist yet leads to making the bucket, in whichever way is chosen.
    @Test func aBucketThatDoesNotExistCanBeMade() throws {
        let error = Self.listing("HTTP 404 NoSuchBucket: The specified bucket does not exist")
        let problem = try #require(BucketAccessProblem(error, bucket: "pictures", credential: Self.key()))
        #expect(problem.reason == .missing && problem.replacement?.createsBucket == true)
        let commands = try #require(problem.grant?.commands)
        #expect(commands.hasPrefix("""
            aws s3api create-bucket --region us-west-2 --bucket pictures \\
              --create-bucket-configuration LocationConstraint=us-west-2
            aws iam put-role-policy
            """))
        // us-east-1 must not be named as a location.
        let east = try #require(RoleBucketGrant(credential: Self.key(region: "auto"), bucket: "pictures", createsBucket: true))
        #expect(east.commands.hasPrefix("aws s3api create-bucket --region us-east-1 --bucket pictures\naws iam"))

        let other = try #require(BucketAccessProblem(error, bucket: "pictures",
                                                     credential: Self.key(role: nil, provider: "Backblaze B2")))
        #expect(other.replacement == nil && other.grant == nil && other.text.contains("Backblaze B2"))
    }

    /// Worth: writing the setup's own policy (`vaulthalla`) again would take the first vault's bucket away. The bucket gets
    /// a policy of its own instead, on the role the credential has.
    @Test func allowingABucketLeavesTheOthersAlone() throws {
        let grant = try #require(RoleBucketGrant(credential: Self.key(), bucket: "pictures"))
        #expect(grant.roleName == "vaulthalla-0123456789ab-Role-1A2B3C" && grant.policyName == "vaulthalla-pictures")
        #expect(grant.commands.contains("--role-name 'vaulthalla-0123456789ab-Role-1A2B3C' --policy-name 'vaulthalla-pictures'"))
        #expect(!grant.commands.contains("create-bucket"))

        let policy = try JSONDecoder().decode(JSONValue.self, from: Data(grant.policy.utf8))
        let statements = try #require(policy["Statement"]?.arrayValue)
        #expect(statements.compactMap { $0["Resource"]?.stringValue } == ["arn:aws:s3:::pictures", "arn:aws:s3:::pictures/*"])
        #expect(statements.allSatisfy { $0["Effect"] == "Allow" })
        // What a vault needs: to list versions, write, delete, and ask an archive for a file.
        let actions = Set(statements.flatMap { $0["Action"]?.arrayValue ?? [] }.compactMap(\.stringValue))
        #expect(actions.isSuperset(of: ["s3:ListBucket", "s3:ListBucketVersions", "s3:PutObject", "s3:GetObject",
                                        "s3:DeleteObjectVersion", "s3:RestoreObject"]))
        #expect(actions.allSatisfy { $0.hasPrefix("s3:") && !$0.contains("*") })
        #expect(grant.console?.absoluteString
            == "https://us-east-1.console.aws.amazon.com/iam/home?region=us-east-1#/roles/details/vaulthalla%2D0123456789ab%2DRole%2D1A2B3C?section=permissions")
    }

    @Test func theRoleIsReadFromItsArn() {
        func grant(_ role: String, _ bucket: String = "pictures") -> RoleBucketGrant? {
            RoleBucketGrant(credential: Self.key(role: role), bucket: bucket)
        }
        #expect(grant("arn:aws:iam::123456789012:role/apps/backup/vault+1")?.roleName == "vault+1")
        let china = grant("arn:aws-cn:iam::123456789012:role/vault")
        #expect(china?.console == nil && china?.policy.contains("arn:aws-cn:s3:::pictures") == true)
        // Nothing that isn't a name gets into a command.
        for role in ["arn:aws:iam::123456789012:role/x'; rm -rf ~'", "arn:aws:iam::123456789012:user/vault", "vault"] {
            #expect(grant(role) == nil, "\(role)")
        }
        for bucket in ["", "Pictures", "a b", "x'; true '", "-pictures"] {
            #expect(grant("arn:aws:iam::123456789012:role/vault", bucket) == nil, "\(bucket)")
        }
    }

    /// Worth: said while choosing, before anything is sent, but only where another bucket is known to use the credential.
    @Test func aSharedCredentialIsPointedOutWhileChoosing() throws {
        func vault(_ id: Int64, key: Int64?, bucket: String?, remotes: [VaultBucket]? = nil) throws -> WsModel.Vault {
            var vault = try VaultBucketsTests.vault()
            (vault.id, vault.apiKeyID, vault.bucket, vault.remotes) = (id, key, bucket, remotes)
            return vault
        }
        let vaults = [try vault(1, key: 3, bucket: "videos"), try vault(2, key: 9, bucket: "other"),
                      try vault(3, key: nil, bucket: nil)]
        #expect(SharedRoleHint.otherBuckets(of: Self.key(), besides: "pictures", in: vaults) == ["videos"])
        #expect(SharedRoleHint.otherBuckets(of: Self.key(), besides: "videos", in: vaults).isEmpty)
        #expect(SharedRoleHint.otherBuckets(of: Self.key(), besides: "", in: vaults).isEmpty)
        #expect(SharedRoleHint.otherBuckets(of: Self.key(role: nil), besides: "pictures", in: vaults).isEmpty)
        #expect(SharedRoleHint.otherBuckets(of: Self.key(id: 5), besides: "pictures", in: vaults).isEmpty)
    }

    /// Worth: the new credential is ready to set up in AWS: a name, the bucket, its region, and Roles Anywhere.
    @Test func aCredentialForTheBucketOpensFilledIn() {
        let draft = CredentialDraft(CredentialSeed(bucket: "pictures", region: "us-west-2", createsBucket: true),
                                    rolesAnywhereAvailable: true)
        #expect(draft.usesRolesAnywhere && draft.setupMissing == nil)
        #expect(draft.setup.name == .value("pictures") && draft.setup.region == .value("us-west-2"))
        #expect(draft.setup.bucket == .value("pictures") && draft.setup.createBucket == true)
        #expect(CredentialSeed(bucket: "pictures", region: "auto").region.isEmpty)
    }
}
